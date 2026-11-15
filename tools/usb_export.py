"""Export a rekordbox USB stick (PIONEER/rekordbox/exportLibrary.db) to a rekordbox-style XML for DeckMix.

Works on a temporary copy of the database; nothing on the stick is written.

    usb_export.py /Volumes/STICK out.xml
"""
import shutil, sys, tempfile, warnings
from pathlib import Path
from urllib.parse import quote
from xml.sax.saxutils import quoteattr

warnings.filterwarnings("ignore")
from pyrekordbox.onelibrary.database import OneLibrary
from pyrekordbox.anlz import AnlzFile

HOT = {1: 0, 2: 1, 3: 2, 5: 3, 6: 4, 7: 5, 8: 6, 9: 7}


def a(v):
    return quoteattr("" if v is None else str(v))


def name_of(obj):
    return getattr(obj, "name", None) or ""


def main():
    vol = Path(sys.argv[1])
    out = Path(sys.argv[2])
    src = vol / "PIONEER/rekordbox/exportLibrary.db"
    if not src.is_file():
        sys.exit("no exportLibrary.db on this stick (export it again with rekordbox 6.8 or newer)")
    tmp = Path(tempfile.mkdtemp(prefix="deckmix-usb-"))
    shutil.copyfile(src, tmp / "exportLibrary.db")
    db = OneLibrary(str(tmp / "exportLibrary.db"))

    cues = {}
    try:
        for c in db.get_cue().all():
            cues.setdefault(c.content_id, []).append(c)
    except Exception:
        pass

    images = {}
    try:
        images = {i.image_id: i.path for i in db.get_image().all() if i.path}
    except Exception:
        pass

    tracks, ids = [], set()
    for t in db.get_content().all():
        if not t.path:
            continue
        path = str(vol) + t.path
        ids.add(t.content_id)
        attrs = {
            "TrackID": t.content_id, "Name": t.title or Path(path).stem,
            "Artist": name_of(getattr(t, "artist", None)), "Album": name_of(getattr(t, "album", None)),
            "Genre": name_of(getattr(t, "genre", None)), "Tonality": name_of(getattr(t, "key", None)),
            "TotalTime": t.length or 0,
            "AverageBpm": f"{t.bpmx100 / 100:.2f}" if t.bpmx100 else "",
            "Location": "file://localhost" + quote(path),
        }
        if t.analysisDataFilePath:
            ext = (vol / t.analysisDataFilePath.lstrip("/")).with_suffix(".EXT")
            if ext.is_file():
                attrs["Anlz"] = str(ext)
        if t.image_id in images:
            art = Path(str(vol) + images[t.image_id])
            if art.is_file():
                attrs["Artwork"] = str(art)
        children = []
        try:
            dat = vol / (t.analysisDataFilePath or "").lstrip("/")
            if dat.is_file():
                f = AnlzFile.parse_file(str(dat))
                if "PQTZ" in f:
                    beats, bpms, times = f.get("beat_grid")
                    if len(times) and bpms[0] > 0:
                        downbeat = times[0] - (int(beats[0]) - 1) * 60 / bpms[0]
                        children.append(f'<TEMPO Inizio="{downbeat:.4f}" Bpm="{bpms[0]:.2f}" Metro="4/4" Battito="1"/>')
        except Exception:
            pass
        for c in cues.get(t.content_id, []):
            ms = getattr(c, "inUsec", None)
            start = ms / 1_000_000 if ms is not None else (getattr(c, "inMsec", 0) or 0) / 1000
            if c.kind == 0:
                children.append(f'<POSITION_MARK Name="" Type="0" Start="{start:.3f}" Num="-1"/>')
            elif c.kind in HOT:
                children.append(f'<POSITION_MARK Name="" Type="0" Start="{start:.3f}" Num="{HOT[c.kind]}"/>')
        head = "<TRACK " + " ".join(f"{k}={a(v)}" for k, v in attrs.items())
        tracks.append(head + (">" + "".join(children) + "</TRACK>" if children else "/>"))

    def tree(items, parent_attr, id_attr, contents_of, is_folder):
        by_parent = {}
        for p in items:
            by_parent.setdefault(getattr(p, parent_attr) or 0, []).append(p)
        for v in by_parent.values():
            v.sort(key=lambda p: p.sequenceNo or 0)

        def node(p, depth):
            pad = "  " * depth
            pid = getattr(p, id_attr)
            kids = by_parent.get(pid, [])
            if is_folder(p) or kids:
                inner = "\n".join(node(k, depth + 1) for k in kids)
                return f'{pad}<NODE Type="0" Name={a(p.name)} Count="{len(kids)}">\n{inner}\n{pad}</NODE>'
            songs = [c for c in contents_of(pid) if c in ids]
            rows = "".join(f'<TRACK Key="{s}"/>' for s in songs)
            return f'{pad}<NODE Name={a(p.name)} Type="1" KeyType="0" Entries="{len(songs)}">{rows}</NODE>'

        roots = by_parent.get(0, [])
        return [node(p, 3) for p in roots]

    pl_entries = {}
    for e in db.get_playlist_content().all():
        pl_entries.setdefault(e.playlist_id, []).append(e)
    playlists = tree(db.get_playlist().all(), "playlist_id_parent", "playlist_id",
                     lambda pid: [e.content_id for e in sorted(pl_entries.get(pid, []), key=lambda e: e.sequenceNo or 0)],
                     lambda p: p.attribute == 1)

    hist_entries = {}
    try:
        for e in db.get_history_content().all():
            hist_entries.setdefault(e.history_id, []).append(e)
        histories = tree(db.get_history().all(), "history_id_parent", "history_id",
                         lambda hid: [e.content_id for e in sorted(hist_entries.get(hid, []), key=lambda e: e.sequenceNo or 0)],
                         lambda p: str(p.attribute) == "1")
    except Exception:
        histories = []
    if histories:
        playlists.append('      <NODE Type="0" Name="HISTORY" Count="%d">\n%s\n      </NODE>' % (len(histories), "\n".join(histories)))

    xml = (
        '<?xml version="1.0" encoding="UTF-8"?>\n<DJ_PLAYLISTS Version="1.0.0">\n'
        '  <PRODUCT Name="DeckMix export of rekordbox USB" Version="1" Company=""/>\n'
        f'  <COLLECTION Entries="{len(tracks)}">\n' + "\n".join("    " + t for t in tracks) + "\n  </COLLECTION>\n"
        f'  <PLAYLISTS>\n    <NODE Type="0" Name="ROOT" Count="{len(playlists)}">\n' + "\n".join(playlists) +
        '\n    </NODE>\n  </PLAYLISTS>\n</DJ_PLAYLISTS>\n'
    )
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(xml, encoding="utf-8")
    db.close()
    shutil.rmtree(tmp, ignore_errors=True)
    print(f"{len(tracks)} tracks, {len(playlists)} top-level playlists -> {out}")


if __name__ == "__main__":
    main()
