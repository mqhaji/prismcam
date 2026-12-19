# PrismCam

Native iOS RAW/HDR camera app built around pure scene-linear RAW processing and a Metal/Swift port of the Prism tone mapping pipeline.

## Requirements

- **iOS:** 27.0+
- **Hardware:** iPhone 13 Pro or newer
- **Toolchain:** Xcode 27+

## Development

```bash
make format  # format Swift sources in place
make lint    # check formatting and style; any finding fails
make build   # unsigned compile check for a device
make test    # unit tests on the iPhone 13 Pro simulator
```

Coding conventions are in [AGENTS.md](AGENTS.md).

## Credits & Upstream

- **Prism Tone Mapping** was created by **Jon ([OopyDoopy](https://github.com/OopyDoopy))** — upstream repository: [OopyDoopy/Prism-Primary-Tool](https://github.com/OopyDoopy/Prism-Primary-Tool) (MIT License).
  - Because upstream Prism is authored in HLSL (`reference/prism_standalone.hlsl` v1.0.0) and JavaScript (`authoring.js`), PrismCam maintains an in-tree Metal Shading Language and Swift port under `PrismCam/Prism/` rather than linking it as a submodule.
- **RenoDX Shader Helpers** (vendored in upstream `prism_standalone.hlsl`) by **Carlos Lopez Jr.** (MIT License).

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full license texts.
