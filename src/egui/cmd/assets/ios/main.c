// Phase 4 driver: same model as phase 3 — Crystal owns the process entry,
// sokol_app takes over via sapp_run -> UIApplicationMain.
int crystal_main_entry(int argc, char **argv);

int main(int argc, char *argv[]) {
  return crystal_main_entry(argc, argv);
}
