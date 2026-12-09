# Compile/run smoke test for the alloc-log hook (tools/alloc_log).
#
#   CRYSTAL_PATH=<repo>/lib:<repo>/tools/alloc_log/shadow:<stdlib> \
#     crystal build tools/alloc_log/smoke.cr -o tmp/alloc_smoke
#   EGUI_ALLOC_LOG=1 ./tmp/alloc_smoke
#
# Allocates a few distinct things so the resolver has something to
# group, and prints nothing else (stdout stays purely the alloc log).

def alloc_some
  arr = [1_u32, 2_u32, 3_u32]        # malloc_atomic (primitive array)
  s = "number " * 8                   # String (malloc)
  h = {"a" => 1, "b" => 2}            # Hash (malloc + realloc growth)
  arr.sum + s.bytesize + h.size
end

def alloc_more
  strings = (1..20).map { |i| "item #{i}" }
  strings.join(',').size + alloc_some
end

5.times { alloc_some }
3.times { alloc_more }
puts "smoke done"
