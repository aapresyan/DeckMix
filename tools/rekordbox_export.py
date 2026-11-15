"""Export the local rekordbox 6/7 library (master.db) to a rekordbox-style XML for DeckMix.

Reads a copy of master.db (rekordbox's own file is never opened for writing), then writes
playlists, BPM, key, memory/hot cues and the first beat of the beat grid.

    ~/DeckMix/tools/.venv/bin/python ~/DeckMix/tools/rekordbox_export.py [out.xml]
"""
import os, shutil, sys, tempfile
from pathlib import Path
from urllib.parse import quote
from xml.sax.saxutils import quoteattr

from pyrekordbox import MasterDatabase as Rekordbox6Database
from pyrekordbox.anlz import AnlzFile

SRC = Path.home() / "Library/Pioneer/rekordbox"
OUT = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.home() / "DeckMix/rekordbox-library.xml"
HOT = {1: 0, 2: 1, 3: 2, 5: 3, 6: 4, 7: 5, 8: 6, 9: 7}   # DjmdCue.Kind -> hot cue A..H


def a(v):
    return quoteattr("" if v is None else str(v))


def main():
    tmp = Path(tempfile.mkdtemp(prefix="deckmix-rb-"))
    for f in SRC.glob("master.db*"):
        shutil.copy2(f, tmp / f.name)
    db = Rekordbox6Database(str(tmp / "master.db"))

    cues = {}
    for c in db.get_cue().all():
        cues.setdefault(str(c.ContentID), []).append(c)

    tracks, ids = [], set()
    for t in db.get_content().all():
        path = t.FolderPath
        if not path:
            continue
        cid = str(t.ID)
        ids.add(cid)
        attrs = {
            "TrackID": cid, "Name": t.Title or Path(path).stem,
            "Artist": t.ArtistName or "", "Album": t.AlbumName or "", "Genre": t.GenreName or "",
            "Tonality": t.KeyName or "", "TotalTime": t.Length or 0,
            "AverageBpm": f"{t.BPM / 100:.2f}" if t.BPM else "",
            "Location": "file://localhost" + quote(path),
        }
        if t.AnalysisDataPath:
            ext = (SRC / "share" / t.AnalysisDataPath.lstrip("/")).with_suffix(".EXT")
            if ext.is_file():
                attrs["Anlz"] = str(ext)
        if t.ImagePath:
            art = SRC / "share" / t.ImagePath.lstrip("/")
            if art.is_file():
                attrs["Artwork"] = str(art)
        children = []
        try:
            dat = SRC / "share" / (t.AnalysisDataPath or "").lstrip("/")
            if dat.is_file():
                f = AnlzFile.parse_file(str(dat))
                if "PQTZ" in f:
                    beats, bpms, times = f.get("beat_grid")
                    if len(times) and bpms[0] > 0:
                        downbeat = times[0] - (int(beats[0]) - 1) * 60 / bpms[0]   # DeckMix wants a bar start
                        children.append(f'<TEMPO Inizio="{downbeat:.4f}" Bpm="{bpms[0]:.2f}" Metro="4/4" Battito="1"/>')
        except Exception:
            pass
        for c in cues.get(cid, []):
            start = (c.InMsec or 0) / 1000
            if c.Kind == 0:
                children.append(f'<POSITION_MARK Name="" Type="0" Start="{start:.3f}" Num="-1"/>')
            elif c.Kind in HOT:
                children.append(f'<POSITION_MARK Name={a(c.Comment)} Type="0" Start="{start:.3f}" Num="{HOT[c.Kind]}"/>')
        head = "<TRACK " + " ".join(f"{k}={a(v)}" for k, v in attrs.items())
        tracks.append(head + (">" + "".join(children) + "</TRACK>" if children else "/>"))

    playlists = db.get_playlist().all()
    by_parent = {}
    for p in playlists:
        by_parent.setdefault(str(p.ParentID), []).append(p)
    for v in by_parent.values():
        v.sort(key=lambda p: p.Seq or 0)

    def node(p, depth):
        pad = "  " * depth
        if p.Attribute == 1:   # folder
            kids = by_parent.get(str(p.ID), [])
            inner = "\n".join(node(k, depth + 1) for k in kids)
            return f'{pad}<NODE Type="0" Name={a(p.Name)} Count="{len(kids)}">\n{inner}\n{pad}</NODE>'
        try:
            songs = [str(s.ID) for s in db.get_playlist_contents(p).all()]
        except Exception:
            songs = []
        songs = [s for s in songs if s in ids]
        rows = "".join(f'<TRACK Key="{s}"/>' for s in songs)
        return f'{pad}<NODE Name={a(p.Name)} Type="1" KeyType="0" Entries="{len(songs)}">{rows}</NODE>'

    roots = by_parent.get("root", []) or [p for p in playlists if str(p.ParentID) not in {str(x.ID) for x in playlists}]
    body = "\n".join(node(p, 2) for p in roots)
    xml = (
        '<?xml version="1.0" encoding="UTF-8"?>\n<DJ_PLAYLISTS Version="1.0.0">\n'
        '  <PRODUCT Name="DeckMix export of rekordbox" Version="1" Company=""/>\n'
        f'  <COLLECTION Entries="{len(tracks)}">\n' + "\n".join("    " + t for t in tracks) + "\n  </COLLECTION>\n"
        f'  <PLAYLISTS>\n    <NODE Type="0" Name="ROOT" Count="{len(roots)}">\n{body}\n    </NODE>\n  </PLAYLISTS>\n</DJ_PLAYLISTS>\n'
    )
    OUT.write_text(xml, encoding="utf-8")
    db.close()
    shutil.rmtree(tmp, ignore_errors=True)
    print(f"{len(tracks)} tracks, {len(playlists)} playlists/folders -> {OUT}")


if __name__ == "__main__":
    main()
