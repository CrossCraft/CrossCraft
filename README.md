<h1 align="center">CrossCraft</h1>
<p align="center">An open-source Minecraft implementation</p>

## What is CrossCraft?

CrossCraft is a monorepo containing clean-room Minecraft reimplementations written in Zig on top of the custom Aether engine. It is developed in phases, one era at a time.

Every era stays within the same source tree, allowing code changes to benefit all versions. For example:
- General engine optimizations or new platforms are available to all versions
- Bug fixes in shared systems (worldgen, networking, rendering, etc.) propagate to all versions

## Current Status & Roadmap

#### Current Phase: Survival Test

| Component | State  |
|-----------|--------|
| Client    | v1.2.1 |
| Server    | v1.2.0 |

#### Next Version: Survival Test v1.3/2.0

**Features:**
* Initial implementation of Survival Test
* PS Vita support
* PSP Ad-Hoc multiplayer

#### Next Phase: Indev

### Client

Classic Client v1.2.1 is a feature-complete, clean-room reimplementation of Minecraft Classic 0.30.

- **Singleplayer and multiplayer** - full client and server support for Classic 0.30
- **Cross-platform** - Linux, macOS, Windows, PSP, 3DS, Switch and Web
- **Cross-compatbile** - Supports ClassicWorld format for broader ecosystem, base protocol compatible with ClassiCube & others
- **Enhanced Multiplayer** - Supports Open to LAN from singleplayer, Multiplayer server browser and CrossCraft.io accounts
- **Full in-game settings UI** - Persistent options and control remapping
- **Accessible UI** - Controller & Item tooltips available

### Server

Classic Server v1.2.0 is a feature-complete Minecraft Classic 0.30 server with scriptable plugins and full support for custom heartbeats.

- **Luau Plugins** - A full plugin creation system allowing custom behavior for desktop servers.
- **Administrative controls** - A full system to administer authenticated or cracked-mode servers.
- **Tiny footprint** - Creates a fixed pool and never grows or OOMs after startup.
- **Configurable** - `server.properties` keys allows granular control over server internals.

## Building

Requirement: Zig (matching `build.zig.zon`'s `minimum_zig_version`)

This working tree uses the new shared Aether APIs. Until the engine dependency
pin includes them, build against the sibling checkout:

```sh
zig build game --fork=/home/n/Desktop/Aether
zig build server --fork=/home/n/Desktop/Aether
zig build test --fork=/home/n/Desktop/Aether
```

See [the migration notes](MIGRATION.md) for API ownership and focused checks.

```
# General
zig build game       # desktop client
zig build server     # standalone server
zig build run-game   # run client locally
zig build run-server # run server locally
zig build test       # unit tests

# Consoles
zig build game -Dtarget=mipsel-psp
zig build game -Dtarget=arm-3ds
zig build game -Dtarget=aarch64-switch

# Web
zig build serve-web
```

## Contributing

Read `STYLE.MD` first. Run `zig fmt` before submitting. Run `zig build test` before opening a PR.

### Architecture and target capabilities

- `src/core` owns shared game logic, world generation, physics, protocol, and saves.
- `src/client` provides the playable game, rendering, input, and UI.
- `src/server` provides the PC-only standalone server and administration.

[`src/capabilities.zig`](src/capabilities.zig) is the single place for game target policy, such as `controls.single_stick`, memory profiles, and packaging choices. Aether supplies hardware facts, worker support, and native services. Add new game target decisions there instead of checking `builtin`, `ae.platform`, or the graphics backend at the call site.

Core and host tools import the std-only `capabilities` module. Client code uses `@import("capabilities").ClientType(ae)` for engine-dependent policy and system hooks. `client/config.zig` selects the runtime memory profile before allocation and applies its budgets; PSP model detection and Old/New 3DS control support remain runtime decisions. Build packaging uses `build_policy` with the requested target rather than the build runner's target.

Client and server hosts install `engine_services`, which connects Core's small
job/storage interfaces to Aether. Shared Core and worldgen modules do not import
Aether or console SDKs.

`tiger_lint.json` bans direct target checks and excludes `src/capabilities.zig` from linting.

## Legal Notice

**NOT AN OFFICIAL MINECRAFT PRODUCT. NOT APPROVED BY OR ASSOCIATED WITH MOJANG OR MICROSOFT.**

CrossCraft is an independent, open-source project. It is not affiliated with, endorsed by, or sponsored by Mojang AB, Microsoft, Sony, Nintendo, or any other entity. Minecraft is a trademark of Mojang Synergies AB.

This project does not use or distribute any source code, textures, sounds, or other assets from Minecraft. All assets are original or third-party CC0 / CC-BY-SA licensed works, with attribution provided in `THIRD_PARTY_NOTICES.md`.

Network protocol compatibility is based on publicly available documentation and independent clean-room reverse engineering.

Console builds rely on existing homebrew environments. CrossCraft does not distribute or require any proprietary console firmware, BIOS, or copyrighted system software. Users are responsible for compliance with their local laws and device terms of service.

CrossCraft is provided "as-is" without warranty and is intended for educational and non-commercial purposes.

See `LICENSE` for the full GPLv2 terms.
