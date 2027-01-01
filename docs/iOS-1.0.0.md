# PurePT 1.0.0 for iPhone and iPad

Working copy for App Store Connect and TestFlight. Requires iOS or iPadOS 17
or later. See the [release guide](iOS-RELEASE.md) for signing and promotion.

## App Store listing

**Name** — PurePT

### English

**Subtitle** — Remote transfer manager

Check your home server from your iPhone or iPad. Connect to your own
Transmission or qBittorrent server to see transfer progress, find errors,
inspect files, and pause or resume tasks. Preview a magnet link or a .torrent
file and choose where to save it on the server.

Free includes one server, PT Safe Mode checks, hit-and-run protection rules,
and four read-only Shortcuts actions. PurePT Mobile Pro adds a combined view
of multiple servers, directory presets, automatic categorization, batch
actions, and sharing from Safari and Files. Buy Pro once for iPhone and iPad.

All transfers run on your server. PurePT provides no content, search service,
or server account. Only transfer material you have permission to use.

### 简体中文

**副标题** — 远程管理下载与做种任务

在 iPhone 或 iPad 上连接自己的 Transmission 或 qBittorrent 服务器。
随时查看任务进度、排查错误、检查文件列表，或暂停和继续任务。
添加磁力链接或 .torrent 文件时，可以先预览，再选择服务器上的保存目录。

免费版支持一台服务器，包含 PT 安全模式检查、保种规则与倒计时，
以及四个只读快捷指令。一次购买 PurePT Mobile Pro，即可在 iPhone 和
iPad 上使用多服务器合并视图、目录预设、自动分类和批量操作，
还可从 Safari 或“文件”直接分享导入。

所有传输均在你的服务器上运行。PurePT 不提供内容、资源搜索或服务器账号。
请仅传输你有权使用的内容。

### Español

**Subtítulo** — Control remoto de descargas

Conecta tu iPhone o iPad a tu propio servidor Transmission o qBittorrent.
Consulta el progreso, revisa errores y archivos, y pausa o reanuda tareas.
Previsualiza enlaces magnet o archivos .torrent y elige la carpeta de destino
en el servidor.

La versión gratuita incluye un servidor, comprobaciones del modo seguro PT,
reglas de tiempo de siembra y cuatro acciones de consulta en Atajos.
Una sola compra de PurePT Mobile Pro para iPhone y iPad permite ver varios
servidores juntos, guardar carpetas, asignar categorías automáticamente,
gestionar tareas en lote y compartir desde Safari y Archivos.

Las transferencias se ejecutan en tu servidor. PurePT no ofrece contenido,
búsqueda de recursos ni cuentas de servidor. Transfiere solo material para
el que tengas permiso.

## TestFlight — What to Test

Connect one test server and check the status of a Linux ISO. Search for it,
open its file list, pause and resume it, and compare the result with the
server. Preview the same input again to check duplicate detection. Check PT
safety and a seeding rule. Try the four read-only Shortcuts with the device
locked and unlocked.

With a sandbox Pro purchase, restore on a second device, add a second
server, and filter the combined list while one server is offline. Share a
.torrent from Files and a magnet link from Safari. Check the server and
directory before adding. Use disposable test tasks for batch actions.
Report the device, OS, server type and steps. Remove addresses, credentials,
tracker URLs and private task names from feedback and screenshots.

## App Review notes (English draft)

PurePT is a remote control for an existing Transmission or qBittorrent
server. The iOS app does not run a peer-to-peer engine, host a catalog, or
search for content. Local network access supports servers on the user's LAN.
User-configured servers may only offer HTTP. The reviewer can use HTTPS.

1. Use Add Server and enter the server type, host, port, path and TLS settings
   supplied in the private review instructions. Use the review credentials
   in App Store Connect. Test the connection and save.
2. Open Transfers and select the preloaded Linux ISO to inspect progress and
   files. Pause and resume the test task. Check PT safety without purchasing.
3. Open the Pro upgrade screen to try the non-consumable purchase or Restore
   Purchases. Add the second review server and open All Servers. In Files,
   share the supplied legal .torrent fixture to PurePT and confirm the target.

## Maintainer gates

- [ ] Supply reachable, isolated review servers and a distinct legal import
      fixture. Test from outside the LAN. Put access details only in App Store
      Connect. Verify the steps above on the signed build.
- [ ] Capture real iPhone and iPad screenshots with safe fixtures. Check the
      support and privacy URLs, data disclosures, age rating, export answers,
      and the HTTP exception explanation before submission.
- [ ] Configure the non-consumable `com.purept.ios.pro`. Confirm storefront
      prices and offer dates against the [pricing plan](../iOS/README.md).
      Verify purchase, reinstall, restore, offline launch, refund and Share
      Extension access in Sandbox. Submit Pro with the app.
- [ ] Test Siri, locked-device privacy and App Group / Keychain access on
      signed devices. Record the TestFlight build and acceptance separately.
      Publish the stable release only once the App Store page is live.
