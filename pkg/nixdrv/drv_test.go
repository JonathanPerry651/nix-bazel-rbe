package nixdrv

import "testing"

func TestParseATerm(t *testing.T) {
	const sample = `Derive([("dev","/nix/store/yswhm937rg2p3dm0xxbixkra8wb46fli-zlib-1.3.1-dev","",""),("out","/nix/store/b6mjyiadysqlh7nps52faznnqmp32604-zlib-1.3.1","","")],[("/nix/store/00000000000000000000000000000000-stdenv.drv",["out"])],["/nix/store/11111111111111111111111111111111-builder.sh"],"x86_64-linux","/nix/store/mjhcjikhxps97mq5z54j4gjjfzgmsir5-bash-5.2p37/bin/bash",["-e","/nix/store/11111111111111111111111111111111-builder.sh"],[("name","zlib-1.3.1"),("outputs","dev out")])`
	drv, err := ParseATerm(sample)
	if err != nil {
		t.Fatalf("ParseATerm failed: %v", err)
	}
	if len(drv.Outputs) != 2 || drv.Outputs[0].Name != "dev" || drv.Outputs[1].Name != "out" {
		t.Fatalf("unexpected outputs: %+v", drv.Outputs)
	}
	if drv.System != "x86_64-linux" {
		t.Fatalf("unexpected system: %q", drv.System)
	}
	if drv.Env["name"] != "zlib-1.3.1" {
		t.Fatalf("unexpected env: %+v", drv.Env)
	}
	if len(drv.InputDrvs["/nix/store/00000000000000000000000000000000-stdenv.drv"]) != 1 {
		t.Fatalf("unexpected inputDrvs: %+v", drv.InputDrvs)
	}
}
