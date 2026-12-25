"""Pillow is not available on iOS; the packer catches the error (NSPiOS sets the icon)."""
LANCZOS = 1


def open(*_a, **_k):
    raise OSError('Pillow is not available on iOS (NSPiOS writes the app icon itself)')
