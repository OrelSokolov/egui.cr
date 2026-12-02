# System port FileImport: the "picked file → app folder" copy every
# send/share screen needs. The ONE door for importing a user-chosen
# file into a proxied folder: any handle combination routes — a real
# path or a SAF document uri as the source, a real path or a SAF tree
# as the destination. It never touches File/FileUtils directly: a
# content:// source cannot be opened with FileUtils.cp, and a copy
# into a SAF tree must go through create/write on document handles.
#
# The copy is streamed in bounded pieces (never a whole file in
# memory) and cooperative (Fiber.yield per piece via Storage#each_chunk
# — don't call inside a DB transaction). Name collisions get a
# "name 2.ext" suffix — the deterministic twin of the providers' "(1)"
# renaming, so the caller can predict the result. Verified: each_chunk
# stops silently on a mid-stream read error, so the finished document
# is stat'ed and size-checked, a short copy deleted. Fail-soft like
# the rest of the ports: nil, never an exception.

require "./storage"

module Egui
  module SystemPorts
    module FileImport
      # Bounded piece for the streaming copy: fewer tree-write
      # roundtrips than Storage's 64 KB default, still bounded memory.
      CHUNK = 256 * 1024

      # Import (copy) file `src` into folder `dst_dir` — both Storage
      # handles (real paths or content uris). Returns the file's name
      # inside `dst_dir`, or nil (unreadable source, `dst_dir` not a
      # folder, copy failed or came short of the source size).
      def self.import(src : String, dst_dir : String) : String?
        source = Storage.stat(src)
        return nil unless source && !source.dir
        return nil if source.name.empty?
        dir = Storage.stat(dst_dir)
        return nil unless dir && dir.dir
        name = unique_name(dst_dir, source.name)
        copy_file(src, dst_dir, name, source.size) ? name : nil
      end

      # First free name in the folder ("base" / "base 2" / …, extension
      # kept). Listing-based, so it works for SAF trees where document
      # ids cannot be path-joined.
      private def self.unique_name(dst_dir : String, base : String) : String
        return base unless Storage.child(dst_dir, base)
        ext = File.extname(base)
        stem = base[...base.size - ext.size]
        n = 2
        while Storage.child(dst_dir, "#{stem} #{n}#{ext}")
          n += 1
        end
        "#{stem} #{n}#{ext}"
      end

      # Create the document first (the STOR pattern: create once, then
      # write pieces — a fresh empty file for a zero-byte source), then
      # stream the source through it: first piece truncates, the rest
      # append. `expected` backs the fail-soft each_chunk: a read error
      # stops the stream silently, so the size is checked afterwards
      # and a short copy deleted.
      private def self.copy_file(src : String, dst_dir : String,
                                 name : String, expected : Int64) : Bool
        handle = Storage.create(dst_dir, name, false)
        return false unless handle
        ok = true
        first = true
        Storage.each_chunk(src, CHUNK) do |chunk|
          ok = Storage.write(handle, chunk, append: !first)
          first = false
          break unless ok
        end
        copied = Storage.stat(handle)
        if !ok || !copied || copied.size != expected
          Storage.delete(handle)
          return false
        end
        true
      end
    end
  end
end
