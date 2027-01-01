# Generate an invite QR code PNG (requires: pip install qrcode pillow)
# Usage: python gen_qr.py "<invite text>" out.png
import sys

def main():
    if len(sys.argv) < 3:
        print("usage: gen_qr.py <text> <out.png>", file=sys.stderr)
        return 2
    try:
        import qrcode
    except ImportError:
        print("qrcode module not installed", file=sys.stderr)
        return 3
    img = qrcode.make(sys.argv[1])
    img.save(sys.argv[2])
    print(sys.argv[2])
    return 0

if __name__ == "__main__":
    sys.exit(main())
