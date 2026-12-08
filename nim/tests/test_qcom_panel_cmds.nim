import std/unittest
import ../qcom_panel_cmds

suite "Qualcomm panel commands":
  test "DCS and generic packets with a delay preserve the C output":
    let dts = "panel { cmd = [05 01 00 00 14 00 01 11 29 01 00 00 00 00 02 01 02]; };"
    check panelCommands(dts, "panel", "cmd") == @[
      "\tmipi_dsi_dcs_write_seq_multi(&dsi_ctx, 0x11); /* exit sleep mode */",
      "\tmipi_dsi_msleep(&dsi_ctx, 20);",
      "\tmipi_dsi_generic_write_seq_multi(&dsi_ctx, 0x01, 0x02);"
    ]

  test "timing properties can use big-endian cells padded with zeros":
    let dts = "panel { timing@1 { cmd = <0x05010000 0x00000129 0x00000000>; }; };"
    check panelCommands(dts, "panel", "cmd", "timing@1") ==
      @["\tmipi_dsi_dcs_write_seq_multi(&dsi_ctx, 0x29); /* display on */"]

  test "PPS, compression and unsupported commands are comments":
    let dts = "panel { cmd = [0a 01 00 00 00 00 01 01 07 01 00 00 00 00 01 00 ff 01 00 00 00 00 00]; };"
    check panelCommands(dts, "panel", "cmd") == @[
      "\t/* PPS packet (1 bytes) left to the driver's drm_dsc_config */",
      "\t/* compression mode 0x00 left to mipi_dsi_compression_mode_multi() */",
      "\t/* UNKNOWN dtype 0xff:  */"
    ]

  test "rejects a truncated packet or nonzero trailing bytes":
    expect ValueError:
      discard panelCommands("panel { cmd = [05 01 00 00 00 00 02 11]; };", "panel", "cmd")
    expect ValueError:
      discard panelCommands("panel { cmd = [ff]; };", "panel", "cmd")

  test "a similarly named property cannot stand in for the requested one":
    expect ValueError:
      discard panelCommands("panel { other-cmd = [05 01 00 00 00 00 01 29]; };", "panel", "cmd")
