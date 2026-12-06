"""The browser holds only a revocable share capability, separate from notebook credentials."""
VIEWER_HTML = """<!doctype html><html lang="en"><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><title>Shared meeting · OpenNotes</title>
<style>:root{color-scheme:light dark}body{max-width:45rem;margin:4rem auto;padding:0 1.2rem;font:17px/1.55 system-ui}small{color:GrayText}pre,textarea{white-space:pre-wrap;overflow-wrap:anywhere;font:inherit}textarea{width:100%;min-height:16rem}button{font:inherit;margin:.5rem .5rem .5rem 0}</style>
<main><small>OpenNotes · Shared meeting</small><h1 id="title">Opening shared meeting…</h1><p id="status" role="status"></p><pre id="summary"></pre>
<section id="editor" hidden><label for="draft">Edit shared summary</label><textarea id="draft"></textarea><button id="save">Save changes</button><button id="reload">Reload published version</button></section>
<section id="transcript" hidden><h2>Transcript</h2><pre id="turns"></pre></section></main>
<script>
const el=id=>document.getElementById(id);
let version=0,generation=0;
async function request(action,body){
 const r=await fetch(location.pathname+'/'+action,{method:'POST',headers:{'Content-Type':'application/json',Authorization:'Bearer '+location.hash.slice(1)},body:JSON.stringify(body),cache:'no-store',credentials:'omit',redirect:'error'});
 const result=await r.json();
 if(!r.ok)throw Error(result.error?.message||'Access unavailable.');
 return result;
}
async function load(){
 const active=++generation;
 el('title').textContent='Opening shared meeting…';el('status').textContent='';
 el('summary').textContent='';el('draft').value='';el('turns').textContent='';
 el('editor').hidden=true;el('transcript').hidden=true;el('save').disabled=false;
 try{
  const d=await request('read',{});
  if(active!==generation)return;
  version=d.version;el('title').textContent=d.title;el('summary').textContent=d.summary;el('draft').value=d.summary;
  el('editor').hidden=d.role!=='editor';el('transcript').hidden=!d.transcript;el('turns').textContent=d.transcript||'';
  el('status').textContent=d.role==='editor'?'You can edit the published summary.':'Viewer access';
 }catch(e){if(active!==generation)return;el('title').textContent='Access unavailable';el('summary').textContent='';el('editor').hidden=true;el('transcript').hidden=true;el('status').textContent=e.message}
}
el('save').onclick=async()=>{
 const active=generation;el('save').disabled=true;
 try{const d=await request('edit',{version,summary:el('draft').value});if(active!==generation)return;version=d.version;el('summary').textContent=d.summary;el('status').textContent='Changes saved.'}
 catch(e){if(active===generation)el('status').textContent=e.message}finally{if(active===generation)el('save').disabled=false}
};
el('reload').onclick=()=>{if(el('draft').value===el('summary').textContent||confirm('Discard your draft and reload the published summary?'))load()};
addEventListener('hashchange',load);
addEventListener('pageshow',e=>{if(e.persisted)load()});
load();
</script></html>"""
