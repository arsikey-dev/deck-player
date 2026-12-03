#!/usr/bin/env python3
"""Deck Player: приём файлов по Wi-Fi.

Небольшой HTTP-сервер: на компьютере в той же сети открываете адрес,
перетаскиваете файлы или папки, они сохраняются на Steam Deck.
О ходе приёма сервер сообщает плееру через IPC mpv (script-message).

Запуск: deck-receiver.py <ipc-socket|-> <папка-назначения> [порт]
"""
import json
import os
import shutil
import socket
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CHUNK = 1024 * 1024


class Reporter:
    def __init__(self, path):
        self.lock = threading.Lock()
        self.sock = None
        if path and path != "-":
            for _ in range(50):
                try:
                    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                    s.connect(path)
                    self.sock = s
                    break
                except OSError:
                    time.sleep(0.2)
            if self.sock:
                threading.Thread(target=self._watch, daemon=True).start()

    def _watch(self):
        # mpv закрылся — завершаемся вместе с ним
        try:
            while self.sock.recv(65536):
                pass
        except OSError:
            pass
        os._exit(0)

    def send(self, **event):
        line = json.dumps(event, ensure_ascii=False)
        print(line, file=sys.stderr, flush=True)
        if not self.sock:
            return
        cmd = json.dumps({"command": ["script-message", "deck-receiver", line]}, ensure_ascii=False) + "\n"
        with self.lock:
            try:
                self.sock.sendall(cmd.encode())
            except OSError:
                pass


def local_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))  # пакет не отправляется, только выбор интерфейса
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


def free_space(path):
    try:
        return shutil.disk_usage(path).free
    except OSError:
        return None


def safe_relpath(raw):
    parts = []
    for p in raw.replace("\\", "/").split("/"):
        p = p.replace("\0", "").strip()
        if p in ("", ".", ".."):
            continue
        if p.startswith("."):
            p = "_" + p[1:]
        parts.append(p[:200])
    return os.path.join(*parts) if parts else None


def unique_path(path):
    if not os.path.exists(path):
        return path
    base, ext = os.path.splitext(path)
    i = 2
    while os.path.exists("%s (%d)%s" % (base, i, ext)):
        i += 1
    return "%s (%d)%s" % (base, i, ext)


PAGE = r"""<!DOCTYPE html>
<html lang="ru"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Deck Player — передача файлов</title>
<style>
:root{--bg:#0b0e13;--card:#141a23;--line:#232b37;--text:#f2f5fa;--muted:#7d8797;--accent:#1a9fff;--ok:#2fd39a;--err:#ff5c7a}
*{box-sizing:border-box}
body{margin:0;min-height:100vh;background:radial-gradient(900px 500px at 10% -10%,#0d3a66 0,transparent 60%),radial-gradient(700px 500px at 100% 110%,#2a1f5c 0,transparent 60%),var(--bg);
color:var(--text);font:16px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",Inter,"Noto Sans",sans-serif}
main{max-width:860px;margin:0 auto;padding:48px 24px 80px}
header{display:flex;align-items:center;gap:16px;margin-bottom:32px}
.logo{width:48px;height:48px;border-radius:14px;background:var(--accent);display:grid;place-items:center;box-shadow:0 8px 30px #1a9fff55}
.logo svg{width:22px;height:22px;margin-left:3px}
h1{font-size:26px;margin:0}.sub{color:var(--muted);font-size:14px}
#drop{border:2px dashed #2f3a4a;border-radius:24px;padding:56px 24px;text-align:center;background:#11161ecc;transition:.15s;cursor:pointer}
#drop.over{border-color:var(--accent);background:#10243a;transform:scale(1.01)}
#drop b{display:block;font-size:22px;margin:14px 0 6px}
#drop span{color:var(--muted)}
.icon{width:64px;height:64px;margin:0 auto;border-radius:50%;background:#1a9fff22;display:grid;place-items:center}
.btns{margin-top:22px;display:flex;gap:12px;justify-content:center;flex-wrap:wrap}
button{font:inherit;font-weight:600;border:0;border-radius:12px;padding:11px 20px;cursor:pointer;color:var(--text);background:#232b37}
button.primary{background:var(--accent)}
button:hover{filter:brightness(1.15)}
.meta{display:flex;justify-content:space-between;color:var(--muted);font-size:14px;margin:26px 4px 10px}
.list{display:flex;flex-direction:column;gap:8px}
.item{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:12px 16px}
.row{display:flex;justify-content:space-between;gap:12px;align-items:baseline}
.name{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-weight:600}
.st{color:var(--muted);font-size:13px;white-space:nowrap}
.bar{height:6px;border-radius:3px;background:#232b37;margin-top:9px;overflow:hidden}
.bar i{display:block;height:100%;width:0;background:var(--accent);border-radius:3px;transition:width .2s}
.done .bar i{background:var(--ok)}.done .st{color:var(--ok)}
.fail .bar i{background:var(--err)}.fail .st{color:var(--err)}
h2{font-size:15px;color:var(--muted);font-weight:600;margin:34px 4px 10px;text-transform:uppercase;letter-spacing:.06em}
.file{display:flex;justify-content:space-between;padding:9px 4px;border-bottom:1px solid var(--line);font-size:14px}
.file span:last-child{color:var(--muted)}
</style></head><body><main>
<header><div class="logo"><svg viewBox="0 0 10 12"><path d="M0 0L10 6L0 12Z" fill="#fff"/></svg></div>
<div><h1>Передача на Steam Deck</h1><div class="sub" id="dest"></div></div></header>

<div id="drop">
  <div class="icon"><svg width="30" height="30" viewBox="0 0 24 24" fill="none" stroke="#1a9fff" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 16V4M6 10l6-6 6 6M4 20h16"/></svg></div>
  <b>Перетащите сюда файлы или папки</b>
  <span>Фильмы, сериалы, музыка, фото — любые размеры</span>
  <div class="btns">
    <button class="primary" id="pickFiles">Выбрать файлы</button>
    <button id="pickDir">Выбрать папку</button>
  </div>
  <input type="file" id="files" multiple hidden>
  <input type="file" id="dir" webkitdirectory hidden>
</div>

<div class="meta"><span id="summary"></span><span id="free"></span></div>
<div class="list" id="queue"></div>
<h2>Уже на Deck</h2><div id="existing"></div>
</main>
<script>
const $=s=>document.querySelector(s);
const fmt=n=>{if(n==null)return"";const u=["Б","КБ","МБ","ГБ","ТБ"];let i=0;while(n>=1024&&i<u.length-1){n/=1024;i++}
  return (i<2||n>=100?Math.round(n):n.toFixed(1)).toString().replace(".",",")+" "+u[i]};
const queue=[];let busy=false;

async function info(){
  try{const r=await fetch("/api/info");const d=await r.json();
    $("#dest").textContent="Сохраняется в "+d.dest;
    $("#free").textContent=d.free!=null?"Свободно на Deck: "+fmt(d.free):"";
    $("#existing").innerHTML=d.files.length?d.files.map(f=>`<div class="file"><span>${esc(f.name)}</span><span>${fmt(f.size)}</span></div>`).join(""):'<div class="file"><span>Пока пусто</span><span></span></div>';
  }catch(e){}
}
const esc=s=>s.replace(/[&<>"]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;"}[c]));

function add(file,path){
  const el=document.createElement("div");el.className="item";
  el.innerHTML=`<div class="row"><span class="name"></span><span class="st">в очереди · ${fmt(file.size)}</span></div><div class="bar"><i></i></div>`;
  el.querySelector(".name").textContent=path;
  $("#queue").prepend(el);queue.push({file,path,el});summary();next();
}
function summary(){const left=queue.length+(busy?1:0);$("#summary").textContent=left?`Осталось файлов: ${left}`:"";}

function next(){
  if(busy||!queue.length)return;busy=true;const job=queue.shift();summary();
  const st=job.el.querySelector(".st"),bar=job.el.querySelector(".bar i");
  const xhr=new XMLHttpRequest();const t0=Date.now();
  xhr.open("PUT","/api/upload?path="+encodeURIComponent(job.path));
  xhr.upload.onprogress=e=>{if(!e.lengthComputable)return;const p=e.loaded/e.total*100;bar.style.width=p+"%";
    const sp=e.loaded/Math.max(1,(Date.now()-t0)/1000);st.textContent=`${Math.floor(p)}% · ${fmt(sp)}/с`;};
  xhr.onload=()=>{busy=false;if(xhr.status==200){job.el.classList.add("done");bar.style.width="100%";st.textContent="готово · "+fmt(job.file.size);info();}
    else{job.el.classList.add("fail");st.textContent="ошибка: "+(xhr.responseText||xhr.status);}summary();next();};
  xhr.onerror=()=>{busy=false;job.el.classList.add("fail");st.textContent="нет связи с Deck";summary();next();};
  xhr.send(job.file);
}

async function walk(entry,prefix){
  if(entry.isFile){await new Promise(res=>entry.file(f=>{add(f,prefix+f.name);res()},res));return;}
  if(entry.isDirectory){const r=entry.createReader();let batch;
    do{batch=await new Promise(res=>r.readEntries(res,()=>res([])));for(const e of batch)await walk(e,prefix+entry.name+"/");}while(batch.length);}
}
const drop=$("#drop");
["dragenter","dragover"].forEach(t=>drop.addEventListener(t,e=>{e.preventDefault();drop.classList.add("over")}));
["dragleave","drop"].forEach(t=>drop.addEventListener(t,e=>{e.preventDefault();drop.classList.remove("over")}));
drop.addEventListener("drop",async e=>{
  const items=[...e.dataTransfer.items].map(i=>i.webkitGetAsEntry&&i.webkitGetAsEntry()).filter(Boolean);
  if(items.length){for(const it of items)await walk(it,"");}
  else for(const f of e.dataTransfer.files)add(f,f.name);
});
$("#pickFiles").onclick=e=>{e.stopPropagation();$("#files").click()};
$("#pickDir").onclick=e=>{e.stopPropagation();$("#dir").click()};
drop.onclick=()=>$("#files").click();
$("#files").onchange=e=>{for(const f of e.target.files)add(f,f.name);e.target.value=""};
$("#dir").onchange=e=>{for(const f of e.target.files)add(f,f.webkitRelativePath||f.name);e.target.value=""};
info();
</script></body></html>
"""


def make_handler(dest, rep):
    class Handler(BaseHTTPRequestHandler):
        server_version = "DeckPlayer"
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def reply(self, code, body, ctype="text/plain; charset=utf-8"):
            data = body.encode() if isinstance(body, str) else body
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            path = urllib.parse.urlparse(self.path).path
            if path == "/":
                self.reply(200, PAGE, "text/html; charset=utf-8")
            elif path == "/api/info":
                files = []
                for root, _, names in os.walk(dest):
                    for n in names:
                        if n.endswith(".part") or n.startswith("."):
                            continue
                        p = os.path.join(root, n)
                        try:
                            st = os.stat(p)
                        except OSError:
                            continue
                        files.append((st.st_mtime, os.path.relpath(p, dest), st.st_size))
                files.sort(reverse=True)
                body = json.dumps({"dest": dest, "free": free_space(dest),
                                   "files": [{"name": n, "size": s} for _, n, s in files[:50]]}, ensure_ascii=False)
                self.reply(200, body, "application/json; charset=utf-8")
            else:
                self.reply(404, "not found")

        def do_PUT(self):
            url = urllib.parse.urlparse(self.path)
            if url.path != "/api/upload":
                self.reply(404, "not found")
                return
            rel = safe_relpath(urllib.parse.parse_qs(url.query).get("path", [""])[0])
            try:
                total = int(self.headers.get("Content-Length", ""))
            except ValueError:
                total = -1
            if not rel or total < 0:
                self.reply(400, "bad request")
                return
            free = free_space(dest)
            if free is not None and total > free - 64 * 1024 * 1024:
                rep.send(event="error", name=rel, message="Недостаточно места")
                self.reply(507, "Недостаточно места на Steam Deck")
                return
            target = unique_path(os.path.join(dest, rel))
            os.makedirs(os.path.dirname(target), exist_ok=True)
            part = target + ".part"
            done, t0, last = 0, time.time(), 0.0
            try:
                with open(part, "wb") as f:
                    while done < total:
                        chunk = self.rfile.read(min(CHUNK, total - done))
                        if not chunk:
                            raise ConnectionError("соединение прервано")
                        f.write(chunk)
                        done += len(chunk)
                        now = time.time()
                        if now - last > 0.3:
                            last = now
                            rep.send(event="progress", name=rel, done=done, total=total,
                                     speed=done / max(0.001, now - t0))
                os.replace(part, target)
            except Exception as e:  # noqa: BLE001 — любая ошибка приёма
                try:
                    os.remove(part)
                except OSError:
                    pass
                rep.send(event="error", name=rel, message=str(e))
                self.close_connection = True
                return
            rep.send(event="received", name=os.path.relpath(target, dest), size=total, free=free_space(dest))
            self.reply(200, "ok")

    return Handler


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    rep = Reporter(sys.argv[1])
    dest = os.path.abspath(sys.argv[2])
    port = int(sys.argv[3]) if len(sys.argv) > 3 else 8765
    try:
        os.makedirs(dest, exist_ok=True)
    except OSError as e:
        rep.send(event="fatal", message="Нет доступа к папке: %s" % e)
        return 1
    server = None
    for p in range(port, port + 10):
        try:
            server = ThreadingHTTPServer(("0.0.0.0", p), make_handler(dest, rep))
            break
        except OSError:
            continue
    if not server:
        rep.send(event="fatal", message="Не удалось открыть порт")
        return 1
    server.daemon_threads = True
    p = server.server_address[1]
    host = socket.gethostname().split(".")[0]
    rep.send(event="ready", url="http://%s:%d" % (local_ip(), p),
             host=("http://%s.local:%d" % (host, p)) if host and host != "localhost" else None,
             free=free_space(dest), dest=dest)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
