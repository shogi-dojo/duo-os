import std/[json, unittest]
import ../duoscreencast/policy

let
  left = %*{"name": "DSI-1", "x": 0, "power": "on", "scale": 2.5}
  right = %*{"name": "DSI-2", "x": 564, "power": "on", "scale": 2.5}
  dark = %*{"name": "DSI-2", "x": 564, "power": "off"}
  panels = %*[left, right]

suite "Screencast panel choices":
  test "position orders the panels and dark panels remain selectable":
    check choices(%*[right, left]) == @[("DSI-1", "Left panel"), ("DSI-2", "Right panel")]
    check choices(%*[left, dark])[1] == ("DSI-2", "Right panel (dark)")

  test "only screenshots can select both panels":
    check choices(panels, screenshot = true)[^1] == (AllPanels, "Both panels")
    check not validAnswer(AllPanels, choices(panels))
    check choices(%*[left], screenshot = true) == @[("DSI-1", "Panel DSI-1")]

  test "ignore malformed entries and decline where the socket is missing":
    check choices(%*[nil, {"x": 3}, "DSI-1"]).len == 0
    check choices(queryOutputs("/nonexistent/duo-wc.sock", timeout = 200)).len == 0

  test "only offered answers are valid":
    check validAnswer("DSI-2", choices(panels))
    check validAnswer(AllPanels, choices(panels, screenshot = true))
    check not validAnswer("HDMI-A-1", choices(panels, screenshot = true))
    check not validAnswer("", choices(panels, screenshot = true))

  test "the chosen panel supplies the fractional scale":
    let outputs = %*[right, {"name": "DSI-1", "scale": 1}]
    check scaleOf(outputs, "DSI-1") == 1.0
    check scaleOf(outputs, AllPanels) == 2.5
    check scaleOf(%*[dark], "DSI-2") == 0.0

suite "Screenshot gate arguments":
  test "the user selection overrides caller region and output":
    check grimCommand(["--", "/tmp/out.png"], "DSI-2", 2.5) ==
      @[RealGrim, "-s", "2.5", "-o", "DSI-2", "--", "/tmp/out.png"]
    check grimCommand(["-g", "0,0 120x120", "-o", "DSI-2", "/tmp/out.png"], "DSI-1") ==
      @[RealGrim, "-o", "DSI-1", "--", "/tmp/out.png"]
    check grimCommand(["-g", "", "--", "/tmp/out.png"], "DSI-1") ==
      @[RealGrim, "-o", "DSI-1", "--", "/tmp/out.png"]

  test "both panels omit the output option":
    check grimCommand(["/tmp/out.png"], AllPanels, 2.5) ==
      @[RealGrim, "-s", "2.5", "--", "/tmp/out.png"]

  test "supported options remain available":
    check grimCommand(["-s", "1", "-t", "jpeg", "-q", "80", "-c", "x.jpg"], "DSI-1", 2.5) ==
      @[RealGrim, "-s", "1", "-t", "jpeg", "-q", "80", "-c", "-o", "DSI-1", "--", "x.jpg"]

  test "refuse colour picking and malformed commands":
    for args in [@["-g", "", "-t", "ppm", "-"], @["-x", "a.png"], @["a.png", "b.png"],
                 @["-g"], @[], @["-h"], @["--", "a.png", "b.png"]]:
      expect Refused:
        discard grimCommand(args, "DSI-1")

suite "Portal developer tool pipelines":
  test "record at an even half size and keep a spaced output path intact":
    let args = recordingArgs(3, 27, (1344'i32, 1892'i32), "/tmp/with spaces/duo.webm", false)
    check args[0 .. 3] == @["-e", "pipewiresrc", "fd=3", "path=27"]
    check "video/x-raw,width=672,height=946" in args
    check args[^1] == "location=/tmp/with spaces/duo.webm"

  test "DMA-BUF mode requests the native memory type and no output file":
    check recordingArgs(3, 27, (0'i32, 0'i32), "", true) ==
      @["-e", "pipewiresrc", "fd=3", "path=27", "do-timestamp=true", "!",
        "video/x-raw(memory:DMABuf)", "!", "fakesink", "sync=false"]
