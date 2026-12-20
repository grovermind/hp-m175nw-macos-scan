# HP LaserJet M175nw scanning on macOS

Lets a Mac scan from an HP LaserJet 100 color MFP M175nw without HP's driver.

macOS scans natively from devices that speak eSCL (AirScan). This printer does not: it speaks an
older SOAP protocol on port 8289. The bridge runs on the Mac, looks like an AirScan scanner, and
translates. It listens on 127.0.0.1 and is advertised to this Mac only.

    Image Capture / Preview -> AirScanScanner (Apple) -> m175-bridge -> printer:8289

Unofficial, and not affiliated with or endorsed by HP. Tested with one M175nw over the network on
macOS 27.2.1 (Apple silicon). Other HP models that use the same protocol may work with changes, but
none have been tried.

## Use

You need Xcode, and the printer on the same network as the Mac (USB is not supported).

    git clone https://github.com/grovermind/hp-m175nw-macos-scan.git
    cd hp-m175nw-macos-scan
    ./install.sh      # build, find the printer, start at login
    ./uninstall.sh    # remove everything install.sh created

Then pick "HP LaserJet 100 colorMFP M175nw" in Image Capture. Allow Local Network access if asked.
If the printer is replaced or renamed, run `./install.sh` again.

## Limits

- Flatbed up to 600 dpi, document feeder up to 300 dpi, color or 8-bit gray.
- No 1-bit black and white: the printer lists it but rejects the request.
- After a feeder jam or a cancelled scan, the printer may refuse new jobs for a minute or two.

## Development

    swift test                                             # no printer needed
    mkdir -p build
    swiftc tools/icc-client.swift -o build/icc-client      # drives a scanner through Apple's framework
    build/icc-client M175nw scan flatbed 150 color /tmp    # end-to-end scan

Log: `~/Library/Logs/m175nw-bridge.log`. Set `M175_TRACE=1` to log each request.
If scans fail with "No route to host", check System Settings > Privacy & Security > Local Network.

## Protocol

SOAP 1.2, namespace `http://tempuri.org/wscn.xsd`, lengths in 1/1000 inch:
`GetScannerElements`, `CreateScanJobRequest`, `GetJobInfo`, `RetrieveImageRequest`, `CancelJobRequest`.
Images come back as JPEG inside a chunked DIME message. First worked out for this model by
[sijisu](https://www.sijisu.eu/posts/writing-hpsimplescan/); this is an independent implementation.

## License

[MIT](LICENSE)
