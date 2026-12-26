# MiDown

Gestor de descargas ligero en la barra de menú de macOS, alternativa a Free Download Manager. Usa [aria2](https://aria2.github.io/) como motor.

## Funciones

- Icono ⬇ en la barra de menú. Muestra la velocidad mientras descarga.
- Descargas HTTP/HTTPS/FTP con hasta 16 conexiones por archivo, reanudación, cola (5 a la vez) y límite de velocidad.
- Sin torrents (quitados a propósito): BitTorrent y Metalink están desactivados en aria2; un enlace a `.torrent` se baja como archivo normal.
- Pegar o arrastrar uno o varios enlaces. Al abrir el popover, si hay un enlace copiado, se rellena solo.
- Ventana de confirmación para las descargas que llegan del navegador: nombre editable, tamaño, sitio de origen y carpeta. Se desactiva con «No volver a preguntar» o desde ⚙ → «Confirmar descargas del navegador».
- Pausar, reanudar, cancelar (los archivos parciales van a la Papelera) y reintentar descargas con error.
- Historial de completadas: abrir, mostrar en Finder, copiar enlace, mover a la Papelera.
- Notificación al terminar (clic → muestra el archivo).
- Las descargas sin terminar sobreviven a reinicios (sesión de aria2).
- Extensión para Brave/Chrome/Edge que captura las descargas del navegador, con sus cookies y referer, y las manda a MiDown. Clic en su icono para activarla o desactivarla. También añade «Descargar con MiDown» al menú contextual de enlaces.

## Compilar e instalar

```sh
brew install aria2
./build.sh
```

Para instalar la extensión, usa ⚙ → «Instalar extensión del navegador…» y sigue los pasos.

Para regenerar los iconos: `swift tools/make_icon.swift && iconutil -c icns AppIcon.iconset && rm -rf AppIcon.iconset`

## Cómo funciona

- La app arranca `aria2c` (de Homebrew) como proceso hijo con RPC en `127.0.0.1:6810`. El secreto se guarda en `~/Library/Application Support/MiDown/rpc.json` (0600). aria2 se cierra solo si MiDown muere (`--stop-with-process`).
- La extensión usa native messaging: el navegador lanza el mismo ejecutable de MiDown con el origen de la extensión como argumento, y este reenvía la descarga a aria2 (abriendo MiDown si no estaba abierto). Los manifiestos del host se escriben en cada arranque en `NativeMessagingHosts` de cada navegador instalado.
- El ID de la extensión es fijo (`pnaogamffengapdeafihicdklcloaghf`) gracias a la `key` de `extension/manifest.json`.
- Datos: `~/Library/Application Support/MiDown/` (`session.txt`, `history.json`, `aria2.log`).

## Requisitos

- macOS 14 Sonoma o posterior (Apple Silicon)
- `aria2` de Homebrew

## Licencia

MIT. Ver [LICENSE](LICENSE).
