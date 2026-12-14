package gjson
import("testing";"net/http")
var _ http.Handler
func TestStudioRegression(t *testing.T) {
if got:=Parse(`18446744073709551616`).Uint();got!=^uint64(0) {t.Fatalf("overflow: %d",got)}
}
