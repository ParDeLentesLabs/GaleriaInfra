"""Genera monitor-red.ico: un cuadro oscuro redondeado con cuatro barras de señal (la última en ámbar, como un aviso).

Uso:  python icono.py   (necesita Pillow; deja el .ico junto a este archivo)
"""
from pathlib import Path

from PIL import Image, ImageDraw

LADO = 256
FONDO = (15, 23, 42, 255)       # #0F172A, el mismo fondo del gadget
BORDE = (51, 65, 85, 255)       # #334155
VERDE = (34, 197, 94, 255)      # #22C55E
AMBAR = (245, 158, 11, 255)     # #F59E0B


def dibujar() -> Image.Image:
    img = Image.new("RGBA", (LADO, LADO), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle((8, 8, LADO - 8, LADO - 8), radius=52, fill=FONDO, outline=BORDE, width=6)

    ancho, hueco, base = 34, 16, 196
    x = (LADO - (4 * ancho + 3 * hueco)) // 2
    for i, alto in enumerate((44, 76, 108, 140)):
        color = AMBAR if i == 3 else VERDE
        d.rounded_rectangle((x, base - alto, x + ancho, base), radius=8, fill=color)
        x += ancho + hueco
    return img


if __name__ == "__main__":
    destino = Path(__file__).with_name("monitor-red.ico")
    dibujar().save(destino, sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
    print(destino)
