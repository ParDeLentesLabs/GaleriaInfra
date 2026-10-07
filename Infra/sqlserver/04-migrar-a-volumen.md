# Sacar la base de la capa del contenedor y ponerla en un volumen

Hoy el contenedor `sqlserver` corre **sin ningún volumen** (`Mounts: []`). Eso significa que
`GaleriaDev.mdf`, su log y los `.bak` viven en la capa de escritura del contenedor: **si el
contenedor se borra o se recrea, la base se va con él**. Y a un contenedor no se le puede agregar un
volumen; hay que crear uno nuevo, así que este es el paso delicado.

## Antes de empezar

- **Ventana de servicio de unos 5 a 10 minutos.** Tres contenedores dependen de este SQL:
  `galeriaapi-dev`, `galeriamantenimiento-api` y `galeriaauth-api`.
- Espacio: la capa pesa **2,55 GB** y en `/` hay **18 GB libres**. Sobra.
- **El contenedor viejo no se borra.** Se renombra y se deja apagado: es la red de seguridad. Se
  borra recién cuando lleves días tranquilo.
- Corre todo como `root` en el VPS: `ssh root@38.250.161.89`.

---

## Paso 0 — Respaldo, y fuera del servidor

```bash
/srv/scripts/03-respaldo-diario.sh
```

Y bájate ese `.bak` a tu máquina antes de seguir. Desde tu PC:

```bash
scp root@38.250.161.89:/srv/respaldos-sql/GaleriaDev_*.bak D:/1_CODE/1_ProyectoGaleia/backups/
```

No sigas hasta tener el archivo en tu disco.

---

## Paso 1 — Bajar lo que escribe

```bash
docker stop galeriaapi-dev galeriamantenimiento-api galeriaauth-api
```

---

## Paso 2 — Apagar SQL limpio

Importante que sea `stop` y no `kill`: SQL necesita cerrar los archivos.

```bash
docker stop sqlserver
docker ps -a --filter name=sqlserver --format '{{.Names}} | {{.Status}}'
```

Tiene que decir `Exited (0)`.

---

## Paso 3 — Copiar todo al disco del servidor

```bash
mkdir -p /srv/mssql
docker cp sqlserver:/var/opt/mssql/. /srv/mssql/
chown -R 10001:10001 /srv/mssql        # el usuario mssql de dentro del contenedor
du -sh /srv/mssql
ls -la /srv/mssql/data/GaleriaDev.mdf /srv/mssql/data/GaleriaDev_log.ldf
```

Los dos archivos tienen que estar y pesar lo mismo que adentro (~72 MB y ~1 GB, o menos si ya
corriste el script 02).

---

## Paso 4 — Guardar el viejo sin borrarlo

```bash
docker rename sqlserver sqlserver-sin-volumen
docker update --restart=no sqlserver-sin-volumen
```

Queda apagado y sin reiniciarse solo, pero entero.

---

## Paso 5 — Levantar el nuevo, con volumen

Las variables (incluida la clave de `sa`) se pasan del viejo al nuevo sin que nadie las escriba ni
las lea:

```bash
docker inspect sqlserver-sin-volumen --format '{{range .Config.Env}}{{println .}}{{end}}' \
  | grep -vE '^(PATH|HOSTNAME)=' > /root/.sqlserver.env
chmod 600 /root/.sqlserver.env

docker run -d \
  --name sqlserver \
  --restart unless-stopped \
  -p 1433:1433 \
  --env-file /root/.sqlserver.env \
  -v /srv/mssql:/var/opt/mssql \
  mcr.microsoft.com/mssql/server:2022-latest

rm -f /root/.sqlserver.env
```

---

## Paso 6 — Verificar antes de devolver el servicio

```bash
sleep 20
docker logs --tail 15 sqlserver
docker inspect sqlserver --format 'montajes: {{json .Mounts}}'
```

Tiene que aparecer el volumen (`/srv/mssql` → `/var/opt/mssql`) y en el log
`SQL Server is now ready for client connections`.

Y que la base esté de verdad:

```bash
docker exec sqlserver bash -c '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "$SA_PASSWORD" -C -W -s"|" -Q "
  SET NOCOUNT ON;
  SELECT name, state_desc, recovery_model_desc FROM sys.databases WHERE database_id > 4;
  SELECT (SELECT COUNT(*) FROM GaleriaDev.dbo.Tienda)     AS Tiendas,
         (SELECT COUNT(*) FROM GaleriaDev.dbo.Inquilino)  AS Inquilinos,
         (SELECT COUNT(*) FROM GaleriaDev.dbo.Movimiento) AS Movimientos;"'
```

Al 23/09/2026 tenían que salir **242 tiendas, 333 inquilinos y 324 movimientos** (más lo que se
registre de acá en adelante). Si los números bailan, no sigas: vete al rollback.

---

## Paso 7 — Devolver el servicio

```bash
docker start galeriaapi-dev galeriamantenimiento-api galeriaauth-api
sleep 10
curl -s -o /dev/null -w 'API dev: %{http_code}\n' https://galeriadev.pardelentes.com/health
```

Tiene que dar `200`. Y entra a la web de dev a mirar cualquier pantalla con datos.

---

## Si algo sale mal: volver atrás

Mientras `sqlserver-sin-volumen` exista, nada se perdió.

```bash
docker stop sqlserver && docker rm sqlserver
docker rename sqlserver-sin-volumen sqlserver
docker update --restart=unless-stopped sqlserver
docker start sqlserver
docker start galeriaapi-dev galeriamantenimiento-api galeriaauth-api
```

Quedas exactamente como antes de empezar.

---

## Días después, cuando ya confíes

```bash
docker rm sqlserver-sin-volumen
```

Recién ahí se libera la capa vieja de 2,55 GB.

---

## De aquí en adelante

Con el volumen puesto puedes borrar, recrear o actualizar el contenedor sin miedo: la base vive en
`/srv/mssql`, en el disco del servidor. Lo que sigue faltando —y esto no lo arregla el volumen— es
una copia **fuera del VPS**. Si se pierde la máquina, se pierde el volumen. El script 03 deja los
respaldos en el mismo servidor; súbelos a otro lado o bájalos a tu PC.
