// SwiftPM runs each parallel XCTest in a separate process. Register before
// XCTest starts in every child, without making test methods install observers.
extern void burin_install_xctest_receipts(void);
__attribute__((constructor)) static void install_receipts(void) {
    burin_install_xctest_receipts();
}
