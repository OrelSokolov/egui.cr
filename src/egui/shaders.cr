# Custom GPU shader seam — the fragment-shader analogue of
# TextureRegistry (see textures.cr).
#
# A backend that can take runtime shader sources (GL compiles the GLSL
# as-is; Metal translates the documented dialect to MSL) turns
# app-authored fragment sources into pipelines and paints them as UI
# quads (Painter#shader → ShaderCmd → egui_cr_shader_quad): the body
# rides on top of a fixed prelude (`v_uv`, `u_res`, `u_time`,
# `u_p0..u_p8`, `frag_color` — see src/c_extensions/sokol_shim.c, the custom
# runtime-shader section). Heads-up:
#
# - GLSL body: the GL backends compile it at runtime (sokol GL/GLES3);
#   the Metal backend TRANSLATES the documented dialect to MSL
#   (sh_csh_glsl_to_msl — vecN/matN token renames, two-arg atan →
#   atan2, GLSL mod as a struct method; the body rides a struct so
#   helper functions see the prelude names like GLSL globals) and
#   runtime-compiles that. Vulkan ships SPIR-V blobs (baked by
#   `rake shaders`) and answers 0 from #create — apps fall back or
#   simply draw nothing.
#   Dialect limits (Metal translation): no textures/samplers, gl_*,
#   discard, ivec/uvec/bvec, matrix constructors.
# - ids are opaque UInt64s like texture ids; the pipeline is
#   materialized lazily on the render thread at first draw.

module Egui
  abstract class ShaderRegistry
    # True when #create hands out real GPU pipelines.
    def graphical? : Bool
      false
    end

    # Compile a fragment shader (a complete GLSL unit on top of the
    # prelude); returns a shader id (0 = failure / unsupported backend).
    abstract def create(body : String) : UInt64

    # Release a shader created by #create — call AFTER the frame that
    # still draws it (the backend drains the request at its next frame
    # start).
    abstract def destroy(id : UInt64) : Nil
  end

  # Headless registry: every create fails (id 0), nothing draws.
  class DummyShaderRegistry < ShaderRegistry
    def create(body : String) : UInt64
      0_u64
    end

    def destroy(id : UInt64) : Nil
    end
  end
end
