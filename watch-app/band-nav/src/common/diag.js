// Module-level object shared between pages (same JS context of the app) so the debug page can show swipe-back/exit diagnostics.
// onBackPress on both pages only COUNTS, it does not block (the system handles the default behaviour).
export const diag = {
  navBack: 0, // number of times the nav page onBackPress was called
  debugBack: 0, // number of times the debug page onBackPress was called
  exitInfo: "" // error of the latest app.terminate() (if it threw); on a successful exit the app is already gone
}
