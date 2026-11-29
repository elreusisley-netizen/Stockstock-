/* Service worker de GoStock.
   Un seul but : que l'application s'ouvre quand le réseau manque.

   Stratégie « réseau d'abord ». Le piège classique d'un service worker
   est de servir indéfiniment une vieille version : ici on essaie
   toujours le réseau en premier, et le cache ne sert que lorsqu'il a
   échoué. Une mise en ligne est donc prise en compte au rechargement
   suivant, sans que personne ait à vider quoi que ce soit.

   Ce qui n'est jamais mis en cache : les appels à Supabase. Les données
   ne doivent pas être servies périmées par surprise — l'application
   garde sa propre photographie, explicitement, et sait le dire.

   feb0f80aeb83 est remplacée à la construction : un nouveau fichier
   produit un nouveau cache, et l'ancien est effacé à l'activation. */
const CACHE = "gostock-feb0f80aeb83";
const COQUILLE = ["./", "./index.html"];

//  Un par un, et non addAll : si une seule entrée manque, addAll
//  rejette et le cache reste vide — on se retrouverait avec un service
//  worker actif qui n'a rien à servir.
self.addEventListener("install", (e) => {
    e.waitUntil(caches.open(CACHE)
        .then((c) => Promise.all(COQUILLE.map((u) => c.add(u).catch(() => { }))))
        .then(() => self.skipWaiting())
        .catch(() => self.skipWaiting()));
});

self.addEventListener("activate", (e) => {
    e.waitUntil(caches.keys()
        .then((noms) => Promise.all(noms.filter((n) => n !== CACHE).map((n) => caches.delete(n))))
        .then(() => self.clients.claim()));
});

self.addEventListener("fetch", (e) => {
    const req = e.request;
    if (req.method !== "GET") return;

    const url = new URL(req.url);
    //  Tout ce qui n'est pas notre propre origine — Supabase en premier
    //  lieu — passe sans que nous nous en mêlions.
    if (url.origin !== self.location.origin) return;

    e.respondWith(
        fetch(req)
            .then((rep) => {
                if (rep && rep.ok && rep.type === "basic") {
                    const copie = rep.clone();
                    caches.open(CACHE).then((c) => c.put(req, copie)).catch(() => { });
                }
                return rep;
            })
            .catch(() => caches.match(req)
                .then((v) => v || caches.match("./index.html"))
                .then((v) => v || new Response(
                    "Hors connexion, et rien en mémoire à afficher.",
                    { status: 503, headers: { "Content-Type": "text/plain; charset=utf-8" } }))));
});
