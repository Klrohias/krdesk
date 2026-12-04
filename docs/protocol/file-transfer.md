# Files service

The Files service lets an authenticated viewer browse a macOS host's configured shared folder, download regular files, and upload new files. The macOS and Android viewers can open a Files session by IP address, public device ID, or a same-account connection. The same host controls for remote assistance and same-account access apply. macOS can also use Files from a Desktop session if the host negotiated it.

The host user selects the shared folder in Remote Settings. The host offers the service while a folder is configured and verifies the current setting at admission. A Files session shares the host's active connection slot with Desktop sessions.

## Request and response

Use a fresh [Files service stream](services.md) for each operation. Frame each `FileRequest` and `FileResponse` with a big-endian unsigned 32-bit byte count followed by at most 65,536 bytes of Protobuf data. File content is streamed as raw bytes. The schema is [files.proto](../../src/protocol/files.proto).

Paths are repeated UTF-8 components relative to the shared folder. The empty path identifies the shared folder for listing. A component is 1–255 UTF-8 bytes and cannot be a dot component, contain a slash or NUL, or use the reserved temporary-upload prefix `.krdesk-upload-`. A path contains at most 64 components. The host opens children relative to a directory descriptor and rejects symbolic links and special files.

| Operation | Viewer sends | Host replies on success |
| --- | --- | --- |
| List | `LIST`, directory path, optional exclusive `after_name` cursor, then FIN | `OK` and up to 128 entries, then FIN. A nonempty `next_page` is the cursor for the next request. |
| Download | `DOWNLOAD`, file path, then FIN | `OK` with the declared size, exactly that many raw bytes, then FIN |
| Upload | `UPLOAD`, destination path and declared size. Wait for `OK`, then send exactly that many raw bytes and FIN. | Initial `OK` permits sending bytes. Final `OK` and FIN confirm the renamed or published file. |

Listings are ordered lexicographically by the unsigned UTF-8 bytes of each name. Listings can change between pages. Directories have size zero in `FileEntry`. A declared file size must be present for uploads and successful download metadata, and must be at most 2⁶³ − 1 bytes. Zero-length files still require FIN. Viewers must consume the exact declared length and verify FIN before reporting success.

The host returns a non-`OK` status and FIN for an invalid path, missing entry, unsupported request, name collision, unavailable share or local I/O failure when it can send a framed response. It resets streams for incomplete or invalid byte transfers. Uploads use a temporary file in the target directory and publish atomically only after the complete payload and FIN. Uploads never replace an existing destination. Viewers delete temporary payloads after cancellation or errors. A viewer that loses the final upload reply can refresh the listing to confirm whether the file was published.
