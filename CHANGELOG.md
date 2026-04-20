# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.5.0] - Unreleased

This release is not published until the `v0.5.0` tag exists.

### Added
- A pinned Go-only generation template used by CI and release verification.

### Fixed
- Include generated Go bindings in module releases so the documented
  `github.com/openjobspec/ojs-proto/gen/go/ojs/v1` package resolves standalone.

## [0.4.0] - 2026-04-20

### Added
- Protocol Buffer definitions for OJS v1 gRPC binding (`proto/ojs/v1/`)
- `OJSService` gRPC service with all core operations (Enqueue, Fetch, Ack, Fail, Heartbeat, Cancel, GetJob)
- Streaming RPCs for worker coordination and real-time events
- Buf configuration (`buf.yaml`, `buf.gen.yaml`) for linting and code generation
- Generated Go code (`gen/`) and TypeScript code (`generated/`)
- README with architecture overview and usage instructions
