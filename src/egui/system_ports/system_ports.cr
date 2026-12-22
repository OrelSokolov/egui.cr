# System ports: the OS/windowing surface an app can call from `update` —
# quit, native file dialogs, and so on. Every port lives in exactly one
# file under `Egui::SystemPorts` (this directory).
#
# Like the rest of the core, ports stay headless-testable: a port either
# shells out through the Crystal stdlib (dialogs, message box, shell,
# notifications, user dirs, app config) or delegates to an installable implementation
# that the backend wires to native calls (quit, window, screen,
# clipboard — see src/egui/driver/sokol.cr).

require "./quit"
require "./dialog"
require "./message_box"
require "./clipboard"
require "./window"
require "./screen"
require "./events"
require "./shell"
require "./notification"
require "./action"
require "./alarm"
require "./requirements"
require "./user_dirs"
require "./storage"
require "./file_import"
require "./app_config"
require "./fonts"
require "./audio"
require "./microphone"
require "./haptics"
require "./share"
require "./wake_lock"
require "./motion"
require "./badge"
require "./android"
require "./ios"
require "./tray"
require "./mobile_tray"
require "./background_tasks"
require "./network"
