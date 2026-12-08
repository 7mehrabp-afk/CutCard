const CACHE='cutcard-shell-v10';
const SHELL=['./cloud.html','./manifest.webmanifest','./icon.svg','./icon-192.png','./icon-512.png'];
self.addEventListener('install',event=>{event.waitUntil(caches.open(CACHE).then(cache=>cache.addAll(SHELL)));self.skipWaiting()});
self.addEventListener('activate',event=>{event.waitUntil(caches.keys().then(keys=>Promise.all(keys.filter(key=>key!==CACHE).map(key=>caches.delete(key)))));self.clients.claim()});
self.addEventListener('fetch',event=>{
  const req=event.request;
  if(req.method!=='GET'||new URL(req.url).origin!==self.location.origin)return;
  if(req.mode==='navigate'){
    const url=new URL(req.url);
    if(url.searchParams.has('card')){event.respondWith(fetch(req));return;}
    event.respondWith(fetch(req).then(response=>{
      if(response.ok){const copy=response.clone();caches.open(CACHE).then(cache=>cache.put('./cloud.html',copy))}
      return response;
    }).catch(()=>caches.match('./cloud.html')));
  }
});
self.addEventListener('push',event=>{
  let payload={title:'CUTCARD',body:'یک اعلان جدید داری.',url:'./cloud.html',tag:'cutcard-push'};
  try{if(event.data){const data=event.data.json();payload={...payload,...data}}}catch(e){if(event.data)payload.body=event.data.text()}
  event.waitUntil(self.registration.showNotification(payload.title,{body:payload.body,tag:payload.tag,icon:'./icon-192.png',badge:'./icon-192.png',dir:'rtl',lang:'fa',data:{url:payload.url||'./cloud.html'},renotify:false}));
});
self.addEventListener('notificationclick',event=>{
  event.notification.close();
  const target=event.notification.data?.url||'./cloud.html';
  event.waitUntil(self.clients.matchAll({type:'window',includeUncontrolled:true}).then(list=>{
    for(const client of list){if('focus' in client){client.navigate(target);return client.focus()}}
    return self.clients.openWindow?self.clients.openWindow(target):undefined;
  }));
});
