"""One private ticket per invocation. Never send the admission code to a QR service."""
import base64, hashlib, html, io, json, os, sys, time, zipfile
from pathlib import Path
import qrcode
from PIL import Image

t = json.load(sys.stdin)
mode = sys.argv[1]
env = os.environ
logo = Path(__file__).with_name("logo.png")
out = sys.stdout.buffer
apple = ("PASS_CERT", "PASS_KEY", "PASS_WWDR", "PASS_TEAM", "PASS_ID")
google = ("WALLET_ACCOUNT", "WALLET_CLASS", "WALLET_LOGO")
fields = [("Event", "title"), ("Termin", "date"), ("Ort", "location"), ("Ticket", "type"), ("Name", "name")]

def encode(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode()

def png(image):
    buf = io.BytesIO()
    image.save(buf, format="PNG")
    return buf.getvalue()

def data(raw):
    return "data:image/png;base64," + base64.b64encode(raw).decode()

if mode == "view":
    links = [("pdf", "PDF herunterladen")]
    if all(env.get(k) for k in apple):
        links.append(("apple", "Apple Wallet"))
    if all(env.get(k) for k in google):
        links.append(("google", "Google Wallet"))
    print("""<!doctype html><html lang="de"><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
    <meta name=robots content="noindex,nofollow"><meta name=referrer content=no-referrer><title>ÖKFB Ticket</title>
    <style>body{background:#121216;color:#201832;font:18px system-ui;margin:18px auto;max-width:390px}
    main{background:white;border-radius:22px;overflow:hidden;padding-bottom:22px}header{background:#321923;padding:18px}
    section{margin:18px 22px;overflow-wrap:anywhere}small{display:block;color:#716b7b;font-size:12px;text-transform:uppercase;letter-spacing:1px}
    a{display:block;background:#d70737;border-radius:12px;color:white;text-decoration:none;padding:14px;text-align:center;margin-top:12px}
    </style><main><header>""")
    print('<img alt="ÖKFB" height="46" src="'+data(logo.read_bytes())+'"></header>')
    for label,key in fields:
        print("<section><small>"+label+"</small>"+html.escape(t[key])+"</section>")
    print('<center style="border-top:2px dashed #ddd"><img width="220" alt="QR" src="'+data(png(qrcode.make(t["code"])))+'"></center></main>')
    for path,label in links:
        print('<a href="'+path+'">'+label+'</a>')

elif mode == "pdf":
    from reportlab.pdfgen.canvas import Canvas
    from reportlab.lib.utils import ImageReader, simpleSplit
    c = Canvas(out, pagesize=(400,760))
    c.setFillColorRGB(.18,.09,.13)
    c.rect(0,670,400,90,fill=1)
    c.drawImage(str(logo),20,680,130,68,mask="auto",preserveAspectRatio=True)
    y = 640
    for label,key in fields:
        c.setFont("Helvetica-Bold",10)
        c.drawString(24,y,label.upper())
        c.setFont("Helvetica",15)
        for line in simpleSplit(t[key],"Helvetica",15,350)[:3]:
            y -= 18
            c.drawString(24,y,line)
        y -= 26
    c.drawImage(ImageReader(io.BytesIO(png(qrcode.make(t["code"])))),90,24,220,220)
    c.save()

elif mode == "apple":
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization as ser
    from cryptography.hazmat.primitives.serialization import pkcs7
    payload = dict(formatVersion=1, organizationName="ÖKFB", description=t["title"],
        passTypeIdentifier=env["PASS_ID"], teamIdentifier=env["PASS_TEAM"], serialNumber=t["code"],
        backgroundColor="rgb(47, 21, 33)", foregroundColor="rgb(255,255,255)", labelColor="rgb(255,175,185)",
        barcodes=[dict(format="PKBarcodeFormatQR",message=t["code"],messageEncoding="iso-8859-1")])
    items = [dict(key=k,label=l,value=t[k]) for l,k in fields]
    payload["eventTicket"] = dict(primaryFields=items[:1],secondaryFields=items[1:3],auxiliaryFields=items[3:])
    files = {"pass.json":encode(payload)}
    for scale,suffix in [(1,""),(2,"@2x"),(3,"@3x")]:
        for key,w,h in [("icon",29,29),("logo",160,50)]:
            img = Image.open(logo).convert("RGBA")
            canvas = Image.new("RGB",(w*scale,h*scale),(47,21,33))
            img.thumbnail(canvas.size)
            canvas.paste(img,((canvas.width-img.width)//2,(canvas.height-img.height)//2),img)
            files[key+suffix+".png"] = png(canvas)
    manifest = encode({k:hashlib.sha1(v).hexdigest() for k,v in files.items()})
    def signing_material(key):
        value = env[key]
        if value.startswith("base64:"):
            return base64.b64decode(value[7:], validate=True)
        return Path(value).read_bytes()

    def cert(key):
        return x509.load_pem_x509_certificate(signing_material(key))

    private = ser.load_pem_private_key(signing_material("PASS_KEY"), password=None)
    files["manifest.json"] = manifest
    files["signature"] = (pkcs7.PKCS7SignatureBuilder().set_data(manifest)
        .add_signer(cert("PASS_CERT"),private,hashes.SHA256()).add_certificate(cert("PASS_WWDR"))
        .sign(ser.Encoding.DER,[pkcs7.PKCS7Options.DetachedSignature,pkcs7.PKCS7Options.Binary]))
    with zipfile.ZipFile(out,"w",zipfile.ZIP_DEFLATED) as z:
        for k,v in files.items():
            z.writestr(k,v)

elif mode == "google":
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import padding
    credential = env["WALLET_ACCOUNT"]
    account = json.loads(base64.b64decode(credential[7:], validate=True)
                         if credential.startswith("base64:") else Path(credential).read_bytes())
    cls = env["WALLET_CLASS"]
    loc = lambda s: {"defaultValue":{"language":"de","value":s}}
    obj = dict(id=cls.split(".")[0]+"."+t["code"],classId=cls,state="ACTIVE",
        cardTitle=loc("ÖKFB"),header=loc(t["title"]),subheader=loc(t["type"]),
        logo={"sourceUri":{"uri":env["WALLET_LOGO"]}},hexBackgroundColor="#301523",
        barcode={"type":"QR_CODE","value":t["code"]},
        textModulesData=[dict(id=k,header=l,body=t[k]) for l,k in fields if k in ["name","date","location"]])
    claims = dict(iss=account["client_email"],aud="google",typ="savetowallet",iat=int(time.time()),origins=[],
                  payload={"genericObjects":[obj]})
    b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=")
    msg = b64(encode({"alg":"RS256","typ":"JWT"}))+b"."+b64(encode(claims))
    key = serialization.load_pem_private_key(account["private_key"].encode(),password=None)
    sig = key.sign(msg,padding.PKCS1v15(),hashes.SHA256())
    out.write(b"https://pay.google.com/gp/v/save/"+msg+b"."+b64(sig))
