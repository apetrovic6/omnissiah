# Connects Chaptarr to SABnzbd and Prowlarr and sets its folders, through the
# apps' own APIs. Runs after every sync, so it only adds or corrects what is
# named here and leaves everything else as the owner set it.
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

CHAPTARR = os.environ["CHAPTARR_URL"]
PROWLARR = os.environ["PROWLARR_URL"]
SABNZBD = os.environ["SABNZBD_URL"]
LIBRARY = os.environ["LIBRARY"]
CHAPTARR_KEY = os.environ["CHAPTARR_API_KEY"]
PROWLARR_KEY = os.environ["PROWLARR_API_KEY"]
SABNZBD_KEY = os.environ["SABNZBD_API_KEY"]


def call(base, key, path, data=None, method=None):
    request = urllib.request.Request(
        f"{base}/api/v1/{path}",
        data=None if data is None else json.dumps(data).encode(),
        headers={"X-Api-Key": key, "Content-Type": "application/json"},
        method=method,
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            body = response.read()
    except urllib.error.HTTPError as error:
        # The apps mask secrets in their answers; the request is not printed.
        raise SystemExit(f"{method or 'GET'} {path}: {error.code} {error.read()[:600]}")
    return json.loads(body) if body else None


def sabnzbd(**query):
    query |= {"output": "json", "apikey": SABNZBD_KEY}
    # No exception text: it could hold the URL, and with it the key.
    try:
        with urllib.request.urlopen(
            f"{SABNZBD}/api?{urllib.parse.urlencode(query)}", timeout=60
        ) as response:
            return json.loads(response.read())
    except (OSError, ValueError):
        raise SystemExit(f"SABnzbd: {query['mode']} failed") from None


def wait(base, key):
    for _ in range(60):
        try:
            request = urllib.request.Request(
                f"{base}/api/v1/system/status", headers={"X-Api-Key": key}
            )
            urllib.request.urlopen(request, timeout=5).close()
            return
        except OSError:
            time.sleep(5)
    raise SystemExit(f"{base} did not answer with this API key")


def provider(base, key, kind, implementation, name, settings, fields):
    """Create or correct one download client or application, by its name."""
    found = [p for p in call(base, key, kind) if p["name"] == name]
    if found:
        item = found[0]
    else:
        schemas = call(base, key, f"{kind}/schema")
        item = next(s for s in schemas if s["implementation"] == implementation)
    item |= {"name": name} | settings
    for field in item["fields"]:
        if field["name"] in fields:
            field["value"] = fields[field["name"]]
    if found:
        call(base, key, f"{kind}/{item['id']}", item, "PUT")
    else:
        call(base, key, kind, item, "POST")
    print(f"{name}: {'updated' if found else 'added'}")


wait(CHAPTARR, CHAPTARR_KEY)
wait(PROWLARR, PROWLARR_KEY)

categories = sabnzbd(mode="get_cats")["categories"]
for category in ("audiobooks", "ebooks"):
    if category not in categories:
        sabnzbd(
            mode="set_config",
            section="categories",
            keyword=category,
            name=category,
            dir=category,
        )
        print(f"SABnzbd category {category}: added")

profiles = call(CHAPTARR, CHAPTARR_KEY, "qualityprofile")
metadata = call(CHAPTARR, CHAPTARR_KEY, "metadataprofile")
folders = {f["path"].rstrip("/") for f in call(CHAPTARR, CHAPTARR_KEY, "rootfolder")}
# FolderType and MetadataProfileType share these numbers.
for kind, number in (("audiobook", 1), ("ebook", 2)):
    path = f"{LIBRARY}/{kind}s"
    if path in folders:
        continue
    quality = next(p["id"] for p in profiles if p["profileType"] == kind)
    meta = next(p["id"] for p in metadata if p["profileType"] == number)
    call(
        CHAPTARR,
        CHAPTARR_KEY,
        "rootfolder",
        {
            "name": f"{kind.capitalize()}s",
            "path": path,
            "folderType": number,
            f"{kind}QualityProfileId": quality,
            f"{kind}MetadataProfileId": meta,
        },
        "POST",
    )
    print(f"Folder {path}: added")

media = call(CHAPTARR, CHAPTARR_KEY, "config/mediamanagement")
wanted = {
    "recycleBin": f"{LIBRARY}/recycle",
    "recycleBinCleanupDays": 30,
    "defaultAudiobookRootFolderPath": f"{LIBRARY}/audiobooks",
    "defaultEbookRootFolderPath": f"{LIBRARY}/ebooks",
}
if any(media[k] != v for k, v in wanted.items()):
    call(CHAPTARR, CHAPTARR_KEY, "config/mediamanagement", media | wanted, "PUT")
    print("Recycle bin and default folders: set")

sab = urllib.parse.urlsplit(SABNZBD)
provider(
    CHAPTARR,
    CHAPTARR_KEY,
    "downloadclient",
    "Sabnzbd",
    "SABnzbd",
    {"enable": True, "removeCompletedDownloads": True, "removeFailedDownloads": True},
    {
        "host": sab.hostname,
        "port": sab.port or 80,
        "useSsl": False,
        "apiKey": SABNZBD_KEY,
        "audiobookCategory": "audiobooks",
        "ebookCategory": "ebooks",
    },
)
provider(
    PROWLARR,
    PROWLARR_KEY,
    "applications",
    "Readarr",
    "Chaptarr",
    {"syncLevel": "fullSync"},
    {
        "prowlarrUrl": PROWLARR,
        "baseUrl": CHAPTARR,
        "apiKey": CHAPTARR_KEY,
        "syncCategories": [3030, 7000, 7010, 7020, 7030, 7040, 7050, 7060],
    },
)
# A changed key reaches the indexers in Chaptarr only through a forced sync.
call(
    PROWLARR,
    PROWLARR_KEY,
    "command",
    {"name": "ApplicationIndexerSync", "forceSync": True},
    "POST",
)
