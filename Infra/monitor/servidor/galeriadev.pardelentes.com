server {
    listen 80;
    listen [::]:80;
    server_name galeriadev.pardelentes.com;
    include snippets/galeria-bloqueos*.conf;

    # El monitor de seguridad solo por HTTPS.
    location = /monitor { return 301 https://$host/monitor/; }
    location /monitor/ { return 301 https://$host$request_uri; }

    location /api/ {
        client_max_body_size 25m;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_pass http://127.0.0.1:5091;
    }

    location / {
        proxy_pass http://127.0.0.1:3006;
    }
}

server {
    listen [::]:443 ssl;
    listen 443 ssl;
    server_name galeriadev.pardelentes.com;
    include snippets/galeria-bloqueos*.conf;

    ssl_certificate /etc/letsencrypt/live/galeriadev.pardelentes.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/galeriadev.pardelentes.com/privkey.pem;
    include /etc/letsencrypt/options-ssl-nginx.conf;
    ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem;

    add_header Cross-Origin-Opener-Policy "same-origin-allow-popups";

    # Monitor de seguridad (Infra/monitor).
    include snippets/galeria-monitor.conf;

    location /api/ {
        client_max_body_size 25m;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_pass http://127.0.0.1:5091;
    }

    location / {
        proxy_pass http://127.0.0.1:3006;
    }
}

server {
    listen [::]:3001 ssl;
    listen 3001 ssl;
    server_name galeriadev.pardelentes.com;
    include snippets/galeria-bloqueos*.conf;

    ssl_certificate /etc/letsencrypt/live/galeriadev.pardelentes.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/galeriadev.pardelentes.com/privkey.pem;
    include /etc/letsencrypt/options-ssl-nginx.conf;
    ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem;

    add_header Cross-Origin-Opener-Policy "same-origin-allow-popups";

    location /api/ {
        client_max_body_size 25m;
        proxy_pass http://127.0.0.1:5091;
    }

    location / {
        proxy_pass http://127.0.0.1:3006;
    }
}
