package chi
import("testing";"net/http")
var _ http.Handler
func TestStudioRegression(t *testing.T) {
r:=NewRouter();h:=func(http.ResponseWriter,*http.Request){};r.Route("/foo",func(r Router){r.Route("/bar",func(r Router){r.Get("/{id}",h)});r.Get("/bar",h)})
 found:=false;err:=Walk(r,func(method,route string,h http.Handler,m ...func(http.Handler)http.Handler)error{if method=="GET"&&route=="/foo/bar"{found=true};return nil});if err!=nil||!found{t.Fatalf("missing handler: %v",err)}
}
