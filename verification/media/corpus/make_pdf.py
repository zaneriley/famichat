import sys, pikepdf, subprocess, datetime
from pikepdf import Pdf, Name, Dictionary, Array, Stream, String
corpus, out = sys.argv[1], sys.argv[2]
jpeg = open(f"{corpus}/jpeg-phone.jpg", "rb").read()

def base(with_marks=True):
    pdf = Pdf.new()
    font = pdf.make_indirect(Dictionary(Type=Name.Font, Subtype=Name.Type1, BaseFont=Name.Helvetica))
    from PIL import Image; import io
    w, h = Image.open(io.BytesIO(jpeg)).size
    image = Stream(pdf, jpeg, Type=Name.XObject, Subtype=Name.Image, Width=w, Height=h,
                   ColorSpace=Name.DeviceRGB, BitsPerComponent=8, Filter=Name.DCTDecode)
    image.Metadata = Stream(pdf, b"<x:xmpmeta>PLANTED picture xmp Tokyo</x:xmpmeta>", Type=Name.Metadata, Subtype=Name.XML)
    content = b"BT /F1 24 Tf 72 720 Td (Minutes of the family meeting) Tj ET q 300 0 0 225 72 440 cm /Im1 Do Q BT /F1 12 Tf 72 400 Td (Second line of the page) Tj ET"
    page = pdf.make_indirect(Dictionary(Type=Name.Page, MediaBox=[0, 0, 612, 792],
        Resources=Dictionary(Font=Dictionary(F1=font), XObject=Dictionary(Im1=image)),
        Contents=Stream(pdf, content)))
    page.PieceInfo = Dictionary(PLANTEDApp=Dictionary(LastModified=String("D:20260101000000Z"), Private=String("PLANTED private data")))
    page.LastModified = String("D:20260101000000Z")
    pdf.pages.append(pikepdf.Page(page))
    if with_marks:
        note = pdf.make_indirect(Dictionary(Type=Name.Annot, Subtype=Name.Text, Rect=[400, 700, 420, 720],
            Contents=String("Check this number"), T=String("PLANTED reviewer"), M=String("D:20260102030405+09'00'"),
            CreationDate=String("D:20260102030405+09'00'")))
        field = pdf.make_indirect(Dictionary(Type=Name.Annot, Subtype=Name.Widget, FT=Name.Tx, Rect=[72, 300, 300, 320],
            T=String("family_name"), V=String("Riverside"), M=String("D:20260102030405+09'00'")))
        pdf.pages[0].Annots = Array([note, field])
        pdf.Root.AcroForm = Dictionary(Fields=Array([field]))
        attached = Stream(pdf, b"milk, eggs, bread\n", Type=Name.EmbeddedFile,
            Params=Dictionary(Size=18, CreationDate=String("D:20260103000000Z"), ModDate=String("D:20260104000000Z")))
        spec = pdf.make_indirect(Dictionary(Type=Name.Filespec, F=String("list.txt"), UF=String("list.txt"), EF=Dictionary(F=attached)))
        pdf.Root.Names = Dictionary(EmbeddedFiles=Dictionary(Names=Array([String("list.txt"), spec])))
    pdf.Root.Metadata = Stream(pdf, b"<?xpacket begin=''?><x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'><rdf:Description rdf:about='' xmlns:dc='http://purl.org/dc/elements/1.1/'><dc:creator><rdf:Seq><rdf:li>PLANTED xmp author</rdf:li></rdf:Seq></dc:creator></rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end='w'?>", Type=Name.Metadata, Subtype=Name.XML)
    pdf.Root.SpiderInfo = Dictionary(V=1.25, C=Array([]))
    pdf.docinfo = pdf.make_indirect(Dictionary(Title=String("PLANTED title"), Author=String("PLANTED author"),
        Subject=String("Tokyo 35.6586 139.7454"), Keywords=String("PLANTED keywords"), Creator=String("PLANTED writer app"),
        Producer=String("PLANTED producer"), CreationDate=String("D:20260101090000+09'00'"), ModDate=String("D:20260105090000+09'00'")))
    return pdf

# 1. A report: text, a camera JPEG as it is, notes, a form field, an attached file, and every kind of metadata.
pdf = base(); pdf.save(f"{out}/pdf-report.pdf", object_stream_mode=pikepdf.ObjectStreamMode.disable, static_id=True, compress_streams=False)
# An old version: exiftool adds a new version to the end of the file; the old title stays in the bytes.
subprocess.run(["exiftool", "-q", "-overwrite_original", "-Title=New title PLANTED", "-Author=PLANTED second author", f"{out}/pdf-report.pdf"], check=True)
# 2. The same in the compact form (object streams), as newer programs write it.
pdf = base(); pdf.save(f"{out}/pdf-compact.pdf", object_stream_mode=pikepdf.ObjectStreamMode.generate, static_id=True)
# 3. Locked with a password.
pdf = base(False); pdf.save(f"{out}/pdf-locked.pdf", encryption=pikepdf.Encryption(user="open", owner="own", R=6), static_id=True)
# 4. Locked against change only (opens with no password).
pdf = base(False); pdf.save(f"{out}/pdf-owner-locked.pdf", encryption=pikepdf.Encryption(user="", owner="own", R=4), static_id=True)
# 5. With a signature dictionary (not a true signature: the rule looks at its shape).
pdf = base(False)
sig = pdf.make_indirect(Dictionary(Type=Name.Sig, Filter=Name("/Adobe.PPKLite"), SubFilter=Name("/adbe.pkcs7.detached"),
    ByteRange=Array([0, 100, 200, 300]), Contents=String(b"\0" * 64), Name=String("PLANTED signer"), M=String("D:20260106000000Z")))
field = pdf.make_indirect(Dictionary(Type=Name.Annot, Subtype=Name.Widget, FT=Name.Sig, Rect=[0, 0, 0, 0], T=String("Signature1"), V=sig))
pdf.pages[0].Annots = Array([field]); pdf.Root.AcroForm = Dictionary(Fields=Array([field]), SigFlags=3)
pdf.save(f"{out}/pdf-signed.pdf", static_id=True)
