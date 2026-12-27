"""Tests for image-server/image_server.py: the request checks, the sd-cli arguments and environment, the
stage-time parsing, the PNG flatten (pure stdlib), the stored-file retention and the response shape.

Run standalone:  python tests/image_server.tests.py
(The repo's Pester runner picks it up through tests/image-server.tests.ps1.)
"""
import contextlib
import io
import json
import os
import struct
import sys
import tempfile
import unittest
from unittest import mock
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "image-server"))
import image_server as isrv  # noqa: E402

CFG = {"exe": "sd-cli", "diffusion_model": "d.gguf", "vae": "v.safetensors", "llm": "l.gguf",
       "backend": "vulkan", "gpu": 0, "quant": "Q4_K_M",
       "args": ["--diffusion-fa", "--vae-tiling", "--vae-tile-overlap", "0.25"],
       "max_n": 4, "max_side": 2048, "steps": 8}


def chunk(t: bytes, d: bytes) -> bytes:
    return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)


def filter_row(orig: bytes, prev_recon: bytes, f: int):
    """The PNG forward filter: (filtered bytes, reconstructed bytes) of one row.  `prev_recon` is the previous
    row's reconstructed bytes (used by filters 2-4)."""
    n, bpp = len(orig), 4
    recon, filt = bytearray(n), bytearray(n)
    for x in range(n):
        left = recon[x - bpp] if x >= bpp else 0
        up = prev_recon[x]
        if f == 1:
            filt[x] = (orig[x] - left) & 255
            recon[x] = (filt[x] + left) & 255
        elif f == 2:
            filt[x] = (orig[x] - up) & 255
            recon[x] = (filt[x] + up) & 255
        elif f == 3:
            p = (left + up) >> 1
            filt[x] = (orig[x] - p) & 255
            recon[x] = (filt[x] + p) & 255
        elif f == 4:
            ul = prev_recon[x - bpp] if x >= bpp else 0
            p = left + up - ul
            pa, pb, pc = abs(p - left), abs(p - up), abs(p - ul)
            pred = left if (pa <= pb and pa <= pc) else (up if pb <= pc else ul)
            filt[x] = (orig[x] - pred) & 255
            recon[x] = (filt[x] + pred) & 255
        else:
            filt[x], recon[x] = orig[x], orig[x]
    return bytes(filt), bytes(recon)


def make_png(w, h, rows, ctype=6, filter_id=0, extra=b""):
    """A PNG of `rows` (list of per-row lists of (r,g,b,a)), every row through forward filter `filter_id`."""
    stride = w * 4
    ihdr = struct.pack(">IIBBBBB", w, h, 8, ctype, 0, 0, 0)
    raw, prev = bytearray(), bytes(stride)
    recon_rows = []
    for row in rows:
        orig = bytearray()
        for px in row:
            orig += bytes(px)
        if filter_id == 0:
            filt = bytes(orig)
            recon = bytes(orig)
        else:
            filt, recon = filter_row(bytes(orig), prev, filter_id)
        raw.append(filter_id)
        raw += filt
        prev = recon
        recon_rows.append(recon)
    return isrv.PNG_SIG + chunk(b"IHDR", ihdr) + extra + chunk(b"IDAT", zlib.compress(bytes(raw))) + chunk(b"IEND", b"")


def sample_rows():
    """Two rows of known RGBA pixels (mixed alpha, a transparent corner, an opaque corner)."""
    return [[(255, 0, 0, 255), (0, 255, 0, 128)],
            [(0, 0, 255, 0), (255, 255, 255, 64)]]


def white_composite(px):
    r, g, b, a = px
    return tuple((c * a + 255 * (255 - a) + 127) // 255 for c in (r, g, b))


class ParseSizeTests(unittest.TestCase):
    def test_defaults(self):
        self.assertEqual(isrv.parse_size(None, 2048), (1024, 1024))
        self.assertEqual(isrv.parse_size("auto", 2048), (1024, 1024))

    def test_valid(self):
        self.assertEqual(isrv.parse_size("1536x864", 2048), (1536, 864))
        self.assertEqual(isrv.parse_size(" 512X512 ", 2048), (512, 512))

    def test_rejected(self):
        for bad in ("100x100", "513x512", "2080x512", "abc", "512", 512, "x512"):
            with self.subTest(bad=bad):
                with self.assertRaises(isrv.ImageRequestError):
                    isrv.parse_size(bad, 2048)


class ParseRequestTests(unittest.TestCase):
    def test_minimal(self):
        job = isrv.parse_request({"prompt": "a hero"}, CFG)
        self.assertEqual((job["width"], job["height"]), (1024, 1024))
        self.assertEqual(job["steps"], 8)
        self.assertEqual(job["n"], 1)
        self.assertEqual(job["response_format"], "b64_json")
        self.assertEqual(job["background"], "auto")
        self.assertIsInstance(job["seed"], int)
        self.assertGreaterEqual(job["seed"], 0)

    def test_fields(self):
        job = isrv.parse_request({"prompt": "p", "size": "512x512", "n": 2, "steps": 4, "seed": 7,
                                  "response_format": "url", "background": "transparent"}, CFG)
        self.assertEqual((job["width"], job["height"], job["n"], job["steps"], job["seed"]),
                         (512, 512, 2, 4, 7))
        self.assertEqual(job["response_format"], "url")
        self.assertEqual(job["background"], "transparent")

    def test_unknown_fields_ignored(self):
        job = isrv.parse_request({"prompt": "p", "quality": "hd", "style": "natural", "user": "u"}, CFG)
        self.assertEqual(job["prompt"], "p")

    def test_rejected(self):
        bad = [{"prompt": ""}, {"prompt": "  "}, {"prompt": "a\0b"}, {"prompt": "x" * 16001},
               {"prompt": "p", "response_format": "jpeg"}, {"prompt": "p", "output_format": "jpeg"},
               {"prompt": "p", "background": "blue"}, {"prompt": "p", "n": 0}, {"prompt": "p", "n": 5},
               {"prompt": "p", "steps": 0}, {"prompt": "p", "steps": 101}, {"prompt": "p", "seed": -1},
               {"prompt": "p", "size": "100x100"}]
        for req in bad:
            with self.subTest(req=req):
                with self.assertRaises(isrv.ImageRequestError):
                    isrv.parse_request(req, CFG)
        with self.assertRaises(isrv.ImageRequestError):
            isrv.parse_request({}, CFG)          # no prompt at all


class SdCliArgsTests(unittest.TestCase):
    def job(self, **over):
        j = {"prompt": "p", "width": 512, "height": 512, "n": 1, "steps": 8, "seed": 42,
             "response_format": "b64_json", "background": "auto"}
        j.update(over)
        return j

    def test_model_card(self):
        cmd = isrv.sd_cli_args(CFG, self.job(), "out/img_%d.png", "work/prompt.txt")
        self.assertEqual(cmd[0], "sd-cli")
        self.assertIn("--diffusion-model", cmd)
        self.assertIn("d.gguf", cmd)
        self.assertIn("--vae", cmd)
        self.assertIn("--llm", cmd)
        self.assertIn("--prompt-file", cmd)
        i = cmd.index("--sigmas")
        self.assertEqual(cmd[i + 1], isrv.TURBO_SIGMAS)          # 8 steps -> Turbo's schedule
        self.assertEqual(cmd[cmd.index("--cfg-scale") + 1], "1.0")
        self.assertEqual(cmd[cmd.index("--sampling-method") + 1], "euler")
        self.assertEqual(cmd[cmd.index("-W") + 1], "512")
        self.assertEqual(cmd[cmd.index("-H") + 1], "512")
        self.assertEqual(cmd[cmd.index("-s") + 1], "42")
        self.assertEqual(cmd[cmd.index("-o") + 1], "out/img_%d.png")
        self.assertEqual(cmd[-4:], ["--diffusion-fa", "--vae-tiling", "--vae-tile-overlap", "0.25"])

    def test_no_sigmas_when_steps_differ(self):
        cmd = isrv.sd_cli_args(CFG, self.job(steps=20), "o.png", "p.txt")
        self.assertNotIn("--sigmas", cmd)

    def test_batch(self):
        cmd = isrv.sd_cli_args(CFG, self.job(n=3), "o.png", "p.txt")
        self.assertEqual(cmd[cmd.index("-b") + 1], "3")
        cmd1 = isrv.sd_cli_args(CFG, self.job(n=1), "o.png", "p.txt")
        self.assertNotIn("-b", cmd1)

    def test_sigma_override(self):
        cfg = dict(CFG, sigmas="1.0,0.5,0.0")
        cmd = isrv.sd_cli_args(cfg, self.job(), "o.png", "p.txt")
        self.assertEqual(cmd[cmd.index("--sigmas") + 1], "1.0,0.5,0.0")


class ImageEnvTests(unittest.TestCase):
    def test_vulkan_gpu(self):
        env = isrv.image_env({"backend": "vulkan", "gpu": 0}, base={"PATH": "x"})
        self.assertEqual(env["GGML_VK_VISIBLE_DEVICES"], "0")

    def test_gpu_list(self):
        env = isrv.image_env({"backend": "vulkan", "gpu": [1, 0]}, base={})
        self.assertEqual(env["GGML_VK_VISIBLE_DEVICES"], "1,0")

    def test_cuda(self):
        env = isrv.image_env({"backend": "cuda", "gpu": 1}, base={})
        self.assertEqual(env["CUDA_VISIBLE_DEVICES"], "1")
        self.assertEqual(env["CUDA_DEVICE_ORDER"], "PCI_BUS_ID")
        self.assertNotIn("GGML_VK_VISIBLE_DEVICES", env)

    def test_no_gpu(self):
        env = isrv.image_env({"backend": "vulkan"}, base={})
        self.assertNotIn("GGML_VK_VISIBLE_DEVICES", env)

    def test_lib_dirs_and_env(self):
        d = tempfile.mkdtemp()
        env = isrv.image_env({"backend": "vulkan", "lib_dirs": [d], "env": {"FOO": "bar"}},
                             base={"PATH": "orig"})
        var = "PATH" if os.name == "nt" else "LD_LIBRARY_PATH"
        self.assertTrue(env[var].startswith(d))
        self.assertIn("orig", env[var])
        self.assertEqual(env["FOO"], "bar")

    def test_backtrace_quiet_by_default(self):
        env = isrv.image_env({}, base={})
        self.assertEqual(env.get("GGML_NO_BACKTRACE"), "1")
        env2 = isrv.image_env({}, base={"GGML_NO_BACKTRACE": "0"})
        self.assertEqual(env2["GGML_NO_BACKTRACE"], "0")        # an existing value is kept


class LogFiguresTests(unittest.TestCase):
    def test_seconds_and_ms(self):
        log = ("get_learned_condition completed, taking 27.18s\n"
               "sampling completed, taking 105.37s\n"
               "decode_first_stage completed, taking 123 ms\n")
        fig = isrv.log_figures(log)
        self.assertAlmostEqual(fig["text_encode_ms"], 27180.0)
        self.assertAlmostEqual(fig["sampling_s"], 105.37)
        self.assertAlmostEqual(fig["vae_decode_s"], 0.123)

    def test_no_lines(self):
        self.assertEqual(isrv.log_figures("nothing here"), {})


class FlattenTests(unittest.TestCase):
    def test_rgba_to_white_all_filters(self):
        rows = sample_rows()
        for f in (0, 1, 2, 3, 4):
            with self.subTest(filter=f):
                png = make_png(2, 2, rows, filter_id=f,
                               extra=chunk(b"tEXt", b"parameters\x00steps=8"))
                out = isrv.flatten_png(png)
                self.assertTrue(out.startswith(isrv.PNG_SIG))
                cs = isrv._png_chunks(out)
                w, h, depth, ctype = struct.unpack(">IIBB", cs[0][1][8:18])
                self.assertEqual((w, h, depth, ctype), (2, 2, 8, 2))       # 8-bit RGB now
                self.assertIn(b"tEXt", [t for t, _ in cs])                 # the parameters chunk survived
                # the flattened picture is 8-bit RGB with filter-0 rows: read it back directly
                raw = zlib.decompress(b"".join(c[8:-4] for t, c in cs if t == b"IDAT"))
                self.assertEqual(len(raw), 2 * (1 + 2 * 3))
                got = []
                for y in range(2):
                    row = raw[y * 7 + 1: y * 7 + 7]
                    for x in range(2):
                        got.append(tuple(row[x * 3: x * 3 + 3]) + (255,))
                want = [white_composite(px) + (255,) for px in [p for row in rows for p in row]]
                self.assertEqual(got, want)

    def test_passthrough_non_rgba(self):
        rgb_png = make_png(2, 2, [[(1, 2, 3, 255)] * 2] * 2, ctype=2)
        self.assertEqual(isrv.flatten_png(rgb_png), rgb_png)

    def test_malformed_raises(self):
        with self.assertRaises(ValueError):
            isrv.flatten_png(b"not a png at all")

    def test_has_alpha(self):
        self.assertTrue(isrv.png_has_alpha(make_png(2, 2, sample_rows())))
        self.assertFalse(isrv.png_has_alpha(make_png(2, 2, sample_rows(), ctype=2)))
        self.assertFalse(isrv.png_has_alpha(b"garbage"))


class RetentionTests(unittest.TestCase):
    def test_store_and_prune(self):
        d = tempfile.mkdtemp()
        gen = isrv.ImageServer({"exe": "x", "diffusion_model": "x", "vae": "x", "llm": "x",
                                "out_dir": d, "keep_files": 3})
        names = []
        for i in range(5):
            n = gen.store(bytes([i]))               # store prunes as it goes (the newest keep_files stay)
            names.append(n)
            os.utime(Path(d) / n, (1000 + i, 1000 + i))   # deterministic mtimes, set before the next prune
        left = sorted(p.name for p in Path(d).glob("*.png"))
        self.assertEqual(left, sorted(names[-3:]))
        self.assertIsNone(gen.file("../etc/passwd"))
        self.assertIsNone(gen.file("no-such.png"))
        self.assertIsNotNone(gen.file(names[-1]))

    def test_file_name_pattern(self):
        self.assertTrue(isrv.FILE_NAME.match("0123456789abcdef0123456789abcdef.png"))
        self.assertFalse(isrv.FILE_NAME.match("0123456789abcdef.png"))
        self.assertFalse(isrv.FILE_NAME.match("evil.png"))


class ResponseTests(unittest.TestCase):
    def gen(self, d):
        return isrv.ImageServer({"exe": "x", "diffusion_model": "x", "vae": "x", "llm": "x",
                                 "out_dir": d, "model_name": "qwen-image-2.1-turbo"})

    def test_b64_shape(self):
        d = tempfile.mkdtemp()
        gen = self.gen(d)
        job = {"prompt": "p", "width": 512, "height": 512, "seed": 7, "n": 2,
                 "response_format": "b64_json", "background": "auto"}
        import base64
        resp = gen.response([b"PNG1", b"PNG2"], job, {"seconds": 1.0}, "http://h:1")
        self.assertEqual(resp["model"], "qwen-image-2.1-turbo")
        self.assertEqual(resp["output_format"], "png")
        self.assertEqual(resp["size"], "512x512")
        self.assertEqual(resp["background"], "opaque")
        self.assertIn("server", resp)
        self.assertEqual(len(resp["data"]), 2)
        self.assertEqual(resp["data"][0]["seed"], 7)
        self.assertEqual(resp["data"][1]["seed"], 8)
        self.assertEqual(base64.b64decode(resp["data"][0]["b64_json"]), b"PNG1")
        self.assertNotIn("strata", resp)                 # the timing object is "server", not Strata's "strata"
        self.assertEqual(resp["data"][0]["revised_prompt"], "p")

    def test_url_shape(self):
        d = tempfile.mkdtemp()
        gen = self.gen(d)
        job = {"prompt": "p", "width": 512, "height": 512, "seed": 3, "n": 1,
                 "response_format": "url", "background": "transparent"}
        resp = gen.response([b"PNGX"], job, {"seconds": 1.0}, "http://h:1")
        url = resp["data"][0]["url"]
        self.assertTrue(url.startswith("http://h:1/v1/images/files/"))
        name = url.rsplit("/", 1)[1]
        self.assertTrue(isrv.FILE_NAME.match(name))
        self.assertEqual((Path(d) / name).read_bytes(), b"PNGX")
        self.assertEqual(resp["background"], "transparent")

    def test_status(self):
        d = tempfile.mkdtemp()
        gen = self.gen(d)
        st = gen.status()
        self.assertTrue(st["enabled"])
        self.assertEqual(st["jobs"], 0)


class DeviceListTests(unittest.TestCase):
    SAMPLE = ("Vulkan0\tAMD Radeon RX 7600M XT\n"
              "Vulkan1\tAMD Radeon RX 6950 XT\n"
              "Vulkan2\tAMD Radeon(TM) Graphics\n"
              "CPU\tAMD Ryzen 7 9800X3D 8-Core Processor\n")

    def test_parse(self):
        self.assertEqual(isrv.parse_device_list(self.SAMPLE),
                         [(0, "AMD Radeon RX 7600M XT"), (1, "AMD Radeon RX 6950 XT"),
                          (2, "AMD Radeon(TM) Graphics")])          # the CPU line is skipped

    def test_parse_skips_malformed(self):
        self.assertEqual(isrv.parse_device_list("garbage\nVulkan0\tX\nnotab\tY\nCUDA1\tZ\n"),
                         [(0, "X"), (1, "Z")])


class GpuResolveTests(unittest.TestCase):
    DEVICES = [(0, "AMD Radeon RX 7600M XT"), (1, "AMD Radeon RX 6950 XT"), (2, "AMD Radeon(TM) Graphics")]

    def resolve(self, cfg):
        with mock.patch.object(isrv, "list_devices", return_value=self.DEVICES):
            isrv.resolve_gpu(cfg, say=lambda s: None)
        return cfg

    def test_numbers_pass_through(self):
        self.assertEqual(self.resolve({"gpu": 1})["gpu"], 1)
        self.assertEqual(self.resolve({"gpu": "0"})["gpu"], 0)
        self.assertEqual(self.resolve({"gpu": "0, 1"})["gpu"], [0, 1])
        self.assertEqual(self.resolve({"gpu": [0, 1]})["gpu"], [0, 1])

    def test_absent(self):
        cfg = {}
        isrv.resolve_gpu(cfg, say=lambda s: None)
        self.assertNotIn("gpu", cfg)

    def test_exact_name(self):
        self.assertEqual(self.resolve({"exe": "x", "gpu": "AMD Radeon RX 6950 XT"})["gpu"], 1)

    def test_case_and_whitespace_insensitive(self):
        self.assertEqual(self.resolve({"exe": "x", "gpu": "  amd  Radeon   rx 6950   xt "})["gpu"], 1)

    def test_partial_unique(self):
        self.assertEqual(self.resolve({"exe": "x", "gpu": "RX 6950 XT"})["gpu"], 1)

    def test_partial_ambiguous_raises(self):
        with self.assertRaises(SystemExit):
            self.resolve({"exe": "x", "gpu": "AMD Radeon"})        # matches all three cards

    def test_unknown_raises(self):
        with self.assertRaises(SystemExit):
            self.resolve({"exe": "x", "gpu": "GeForce RTX 4090"})

    def test_no_devices_raises(self):
        cfg = {"exe": "x", "gpu": "RX 6950 XT"}
        with mock.patch.object(isrv, "list_devices", return_value=[]):
            with self.assertRaises(SystemExit):
                isrv.resolve_gpu(cfg, say=lambda s: None)

    def test_name_list_and_commas(self):
        self.assertEqual(self.resolve({"exe": "x", "gpu": ["RX 7600M XT", "RX 6950 XT"]})["gpu"], [0, 1])
        self.assertEqual(self.resolve({"exe": "x", "gpu": "RX 7600M XT, RX 6950 XT"})["gpu"], [0, 1])

    def test_logs_the_resolution(self):
        seen = []
        cfg = {"exe": "x", "gpu": "RX 7600M XT"}
        with mock.patch.object(isrv, "list_devices", return_value=self.DEVICES):
            isrv.resolve_gpu(cfg, say=seen.append)
        self.assertTrue(any("resolved to 0" in s for s in seen))

    def test_real_list_devices_output_shape(self):
        # the exact stdout shape sd-cli produces on this PC (verified live), parsed end to end
        raw = ("Vulkan0\tAMD Radeon RX 7600M XT\nVulkan1\tAMD Radeon RX 6950 XT\n"
               "Vulkan2\tAMD Radeon(TM) Graphics\nCPU\tAMD Ryzen 7 9800X3D 8-Core Processor\n")
        devices = isrv.parse_device_list(raw)
        self.assertEqual(isrv._match_gpu("RX 7600M XT", devices), 0)
        self.assertEqual(isrv._match_gpu("AMD Radeon RX 6950 XT", devices), 1)


class ApiKeyTests(unittest.TestCase):
    def test_cfg_key_wins(self):
        self.assertEqual(isrv.resolve_api_key({"api_key": "k", "api_key_env": "X"}), "k")

    def test_process_env(self):
        with mock.patch.dict(os.environ, {"IMG_KEY": "from-env"}, clear=False):
            self.assertEqual(isrv.resolve_api_key({"api_key_env": "IMG_KEY"}), "from-env")

    def test_registry_fallback_when_process_env_missing(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            with mock.patch.object(isrv, "_user_env", return_value="from-registry"):
                self.assertEqual(isrv.resolve_api_key({"api_key_env": "IMG_KEY"}), "from-registry")

    def test_nothing_configured(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            with mock.patch.object(isrv, "_user_env", return_value=""):
                self.assertEqual(isrv.resolve_api_key({"api_key_env": "IMG_KEY"}), "")


class LoadConfigTests(unittest.TestCase):
    def test_yaml_config(self):
        d = tempfile.mkdtemp()
        p = Path(d) / "cfg.yaml"
        p.write_text("port: 18082\ngpu: 0\nflatten: true\n", encoding="utf-8")
        self.assertEqual(isrv.load_config(str(p)), {"port": 18082, "gpu": 0, "flatten": True})

    def test_missing(self):
        with self.assertRaises(SystemExit):
            isrv.load_config(str(Path(tempfile.mkdtemp()) / "nope.yaml"))

    def test_invalid(self):
        d = tempfile.mkdtemp()
        p = Path(d) / "bad.yaml"
        p.write_text("x: 'oops\n", encoding="utf-8")
        with self.assertRaises(SystemExit):
            isrv.load_config(str(p))


class DisconnectNoiseTests(unittest.TestCase):
    """A client that vanishes on its keep-alive connection must not print a traceback."""

    def _handle_error_output(self, exc):
        srv = isrv.QuietThreadingHTTPServer(("127.0.0.1", 0), isrv.Handler)
        buf = io.StringIO()
        try:
            try:
                raise exc
            except type(exc):
                with contextlib.redirect_stderr(buf):
                    srv.handle_error(None, ("127.0.0.1", 50000))
        finally:
            srv.server_close()
        return buf.getvalue()

    def test_connection_reset_is_silent(self):
        out = self._handle_error_output(ConnectionResetError(10054, "forced close by the client"))
        self.assertEqual("", out)

    def test_broken_pipe_is_silent(self):
        out = self._handle_error_output(BrokenPipeError(32, "broken pipe"))
        self.assertEqual("", out)

    def test_other_errors_still_print(self):
        out = self._handle_error_output(ValueError("boom"))
        self.assertIn("boom", out)


if __name__ == "__main__":
    unittest.main(verbosity=2)