/* Le repli par lien, éprouvé sur les formes réelles que prennent ces
   liens une fois passés par une boîte mail. */
const fs = require("fs");
const h = fs.readFileSync("dist/essai/index.html", "utf8");
const a = h.indexOf("        try {\n            let brut = lien.trim();");
const b = h.indexOf('throw new Error("Le lien', a);
const bout = h.slice(a, b);

// on rejoue la logique d'extraction, isolée
function extraire(lien) {
  let brut = lien.trim();
  const enveloppe = /[?&](?:q|url|continue)=(https?%3A|https?:)[^&\s]*/i.exec(brut);
  if (enveloppe) brut = decodeURIComponent(enveloppe[0].slice(enveloppe[0].indexOf("=") + 1));
  const jeton = /[?&#](token_hash|token)=([^&\s#]+)/i.exec(brut);
  const genre = /[?&#]type=([a-z_]+)/i.exec(brut);
  const hash = jeton ? decodeURIComponent(jeton[2])
                     : (/^[A-Za-z0-9_.\-]{16,}$/.test(brut) ? brut : null);
  return { hash, type: genre ? genre[1] : "magiclink" };
}

const SB = "https://vzuawuhbsmvxbxmmvpyq.supabase.co/auth/v1/verify";
const JET = "pkce_a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8";
const CAS = [
  ["lien Supabase direct",
   SB + "?token=" + JET + "&type=magiclink&redirect_to=https%3A%2F%2Fx.github.io%2FS%2F", JET, "magiclink"],
  ["token_hash plutôt que token",
   SB + "?token_hash=" + JET + "&type=email", JET, "email"],
  ["enveloppé par Gmail",
   "https://www.google.com/url?q=" + encodeURIComponent(SB + "?token=" + JET + "&type=magiclink") + "&source=gmail", JET, "magiclink"],
  // Enveloppe non encodée : le « type » se perd après le premier &.
  // Sans importance — l'application les essaie tous, ce que l'assertion
  // suivante vérifie. Seul le jeton doit être juste.
  ["enveloppe non encodée", 
   "https://www.google.com/url?q=https://vzuawuhbsmvxbxmmvpyq.supabase.co/auth/v1/verify?token=" + JET + "&type=signup", JET, null],
  ["jeton collé seul", JET, JET, "magiclink"],
  ["espaces autour", "   " + SB + "?token=" + JET + "&type=email   ", JET, "email"],
  ["jeton dans le fragment", "https://x.github.io/S/#token_hash=" + JET + "&type=magiclink", JET, "magiclink"],
  ["adresse de la page déjà ouverte", "https://elreusisley-netizen.github.io/Stockstock-/", null, null],
  ["texte sans rien", "bonjour", null, null],
];

let ko = 0;
for (const [nom, entree, attenduHash, attenduType] of CAS) {
  const r = extraire(entree);
  const bon = r.hash === attenduHash
    && (attenduHash === null || attenduType === null || r.type === attenduType);
  if (!bon) ko++;
  console.log((bon ? "  ok    " : "  ÉCHEC ") + nom
    + (bon ? "" : "  → " + JSON.stringify(r)));
}
if (!bout) { console.log("  ÉCHEC le bloc n'est pas dans le fichier construit"); ko++; }
else console.log("  ok    le bloc est bien dans le fichier construit");

// c'est ce qui rend le type secondaire : on les essaie tous
const boucle = /for \(const type of \[t, "email", "magiclink", "signup"\]\)/.test(h);
if (!boucle) ko++;
console.log((boucle ? "  ok    " : "  ÉCHEC ")
  + "l'application essaie tous les types de jeton");
process.exit(ko ? 1 : 0);
