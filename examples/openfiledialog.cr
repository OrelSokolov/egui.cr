# Native file dialogs through SystemPorts (zenity/kdialog, fiber-backed
# and never blocking the frame loop): pick a file, then a destination to
# copy it to, and pick a folder. The chosen paths arrive in the on_done
# callbacks a few frames later — the app state updates and the UI
# reflects it.
#
# A folder pick is NOT a plain path on every platform: the callback gets
# a root handle that must go through `Storage.resolve_pick` (a validated
# path on desktop, a content:// root handle on Android), and the tree is
# then read through `SystemPorts::Storage` — the only door to storage
# outside the app dirs on Android.

require "../src/egui/driver_selector"

class OpenFileDialogApp < Egui::App
  @picked : String? = nil
  @picked_many : Array(String) = [] of String
  @save_to : String? = nil
  @folder : String? = nil
  @folder_entries = [] of Egui::SystemPorts::Storage::Entry
  @status = "Nothing picked yet."

  def update(ctx : Egui::Context) : Nil
    ctx.central_panel do |ui|
      ui.heading("Open file dialog")
      ui.label(@status)
      ui.separator

      if ui.button("Open file…").clicked?
        @status = "Opening dialog…"
        Egui::SystemPorts::OpenFileDialog.show(
          title: "Pick any file",
          filters: [] of String
        ) do |path|
          if path
            @picked = path
            @status = "Picked: #{path}"
          else
            @status = "Canceled."
          end
        end
      end

      if ui.button("Open several files…").clicked?
        @status = "Opening multi dialog…"
        Egui::SystemPorts::OpenFileDialog.show_multiple(
          title: "Pick any files",
          filters: [] of String
        ) do |paths|
          if paths
            @picked_many = paths
            @status = "Picked #{paths.size} files."
          else
            @status = "Canceled."
          end
        end
      end

      unless @picked_many.empty?
        ui.label("Multi pick:")
        @picked_many.each { |p| ui.label("  • #{p}") }
      end

      ui.separator

      if ui.button("Choose folder…").clicked?
        @status = "Opening folder dialog…"
        Egui::SystemPorts::PickFolderDialog.show(
          title: "Pick any folder"
        ) do |pick|
          # The pick is a root handle, not a path: resolve it through
          # Storage before touching it.
          root = Egui::SystemPorts::Storage.resolve_pick(pick)
          if root
            @folder = root
            @folder_entries = Egui::SystemPorts::Storage.entries(root) ||
                              [] of Egui::SystemPorts::Storage::Entry
            @status = "Picked folder: #{Egui::SystemPorts::Storage.display_name(root)}"
          else
            @folder = nil
            @folder_entries = [] of Egui::SystemPorts::Storage::Entry
            @status = pick ? "Unusable pick." : "Canceled."
          end
        end
      end

      if (folder = @folder)
        # The full handle exactly as the platform delivered it: a real
        # filesystem path on desktop, a SAF content:// tree handle on
        # Android — "the path as is", before any cosmetic mapping.
        ui.label("Path (as picked): #{folder}")
        # What the system actually sees through the handle — proof the
        # pick is usable, not just a string that arrived.
        if (st = Egui::SystemPorts::Storage.stat(folder))
          ui.label("stat: name=#{st.name} dir=#{st.dir} " \
                   "entries=#{@folder_entries.size} " \
                   "mtime=#{Time.unix(st.mtime).to_s("%Y-%m-%d %H:%M")}")
        else
          ui.label("stat: unreadable")
        end
        {% if flag?(:android) %}
          ui.label("SAF handle — all access (list/read/write) goes through SystemPorts::Storage; it is not a POSIX path.")
        {% else %}
          ui.label("Plain path — File/Dir work on it directly too.")
        {% end %}
        ui.label("Contents (#{@folder_entries.size} entries):")
        @folder_entries.first(20).each do |e|
          ui.label("  • #{e.name}#{e.dir ? "/" : ""} (#{e.size} B)")
        end
        ui.label("  …") if @folder_entries.size > 20
        # Actually USE the picked handle end-to-end: read the first file
        # in the tree through the same Storage port that listed it.
        if (file = @folder_entries.find { |e| !e.dir })
          text = begin
            Egui::SystemPorts::Storage.read_text(file.handle)
          rescue
            nil
          end
          if text
            snippet = text.size > 80 ? "#{text[0, 80]}…" : text
            ui.label("Read #{file.name} (#{text.size} bytes): #{snippet}")
          else
            ui.label("Read #{file.name}: unreadable")
          end
        end
      end

      if (p = @picked)
        ui.label("Source: #{p}")
        if ui.button("Choose destination…").clicked?
          Egui::SystemPorts::SaveFileDialog.show(
            title: "Copy #{File.basename(p)} to…",
            default_name: File.basename(p)
          ) do |dest|
            if dest
              begin
                File.copy(p, dest)
                @save_to = dest
                @status = "Copied to: #{dest}"
              rescue e : IO::Error | File::Error
                @status = "Copy failed: #{e.message}"
              end
            end
          end
        end
        ui.label("Destination: #{@save_to || "(none)"}") if @save_to
      end

      if Egui::SystemPorts::AsyncDialogs.pending?
        ui.spinner
        ui.label("Dialog is open — the UI keeps running.")
      end
    end
  end
end

Egui.run(OpenFileDialogApp.new,
  title: "egui-cr — file dialogs", width: 520, height: 320,
  inspector: :hidden)
