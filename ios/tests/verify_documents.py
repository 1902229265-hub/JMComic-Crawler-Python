"""Check the processed application Info.plist, not just the Xcode settings."""
import plistlib
from pathlib import Path
import sys

info = plistlib.loads(Path(sys.argv[1]).read_bytes())
assert info["LSSupportsOpeningDocumentsInPlace"] and info["UIFileSharingEnabled"]
cbz, = [t for t in info["UTImportedTypeDeclarations"]
        if "cbz" in t["UTTypeTagSpecification"].get("public.filename-extension", [])]
assert "public.zip-archive" in cbz["UTTypeConformsTo"]
types = {t for row in info['CFBundleDocumentTypes'] if row["CFBundleTypeRole"] == 'Viewer'
         for t in row['LSItemContentTypes']}
assert types == {"public.zip-archive", "com.adobe.pdf", cbz["UTTypeIdentifier"]}, types
print("Document types verified:", sorted(types))
