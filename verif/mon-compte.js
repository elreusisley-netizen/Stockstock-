/* L'écran « Mon mot de passe » : ce qu'il refuse, et ce qu'il envoie. */
const fs = require("fs"), path = require("path"), cp = require("child_process");
const { chromium } = require("playwright");
const RACINE = path.join(__dirname);
const SORTIE = "/home/claude/stock/verif/compte";
const FAUX = fs.readFileSync("/home/claude/stock/verif/faux-supabase.js", "utf8");
const PORT = 8143;
const P = require("/home/claude/stock/verif/ecran-pilotage-jeu.js");

let echecs = 0;
const essai = (l, ok, d) => { if (!ok) echecs++;
  console.log((ok ? "  ok    " : "  ÉCHEC ") + l + (ok || !d ? "" : "\n          " + d)); };

(async () => {
  fs.rmSync(SORTIE, { recursive: true, force: true });
  fs.mkdirSync(SORTIE, { recursive: true });
  let html = fs.readFileSync("/home/claude/stock/dist/blanc-boutique/index.html", "utf8");
  const a = html.lastIndexOf("<script>");
  html = html.slice(0, a) + "<script>window.__JEU=" + JSON.stringify(P.jeu) +
    ";</script>\n<script>" + FAUX + "</script>\n" + html.slice(a);
  fs.writeFileSync(path.join(SORTIE, "index.html"), html);
  const srv = cp.spawn("python3", ["-m", "http.server", String(PORT), "--bind", "127.0.0.1",
    "--directory", SORTIE], { stdio: "ignore" });
  await new Promise((r) => setTimeout(r, 800));
  const nav = await chromium.launch();
  const p = await nav.newPage({ viewport: { width: 414, height: 896 }, deviceScaleFactor: 2 });
  await p.goto("http://127.0.0.1:" + PORT + "/");
  await p.waitForTimeout(1600);

  await p.getByText("Réglages", { exact: true }).last().click();
  await p.waitForTimeout(700);
  let t = await p.evaluate(() => document.body.innerText);
  essai("l'entrée Mon mot de passe est dans les réglages", t.includes("Mon mot de passe"));

  await p.getByText("Mon mot de passe", { exact: true }).click();
  await p.waitForTimeout(600);
  t = await p.evaluate(() => document.body.innerText);
  await p.screenshot({ path: path.join(SORTIE, "1-ecran.png") });
  essai("l'adresse connectée est rappelée", t.includes("patron@maison.cd"));
  essai("il est dit que ça vaut sur tous les appareils", t.includes("tous tes appareils"));
  essai("l'absence de réinitialisation par email est dite",
        t.includes("pas de réinitialisation par email"));

  const champs = p.locator("input[type=password]");
  essai("deux champs, pour éviter la faute de frappe", await champs.count() === 2);

  await champs.nth(0).fill("court");
  await p.waitForTimeout(300);
  t = await p.evaluate(() => document.body.innerText);
  essai("un mot de passe trop court est refusé", t.includes("Huit caractères au minimum"));

  await champs.nth(0).fill("motdepasse1");
  await champs.nth(1).fill("motdepasse2");
  await p.waitForTimeout(300);
  t = await p.evaluate(() => document.body.innerText);
  essai("deux saisies différentes sont refusées", t.includes("ne sont pas identiques"));

  const bloque = await p.evaluate(() => {
    const b = [...document.querySelectorAll("button")]
      .find((x) => x.textContent.trim() === "Changer mon mot de passe");
    return b ? b.disabled : null;
  });
  essai("le bouton reste bloqué tant que ça ne correspond pas", bloque === true);

  await champs.nth(1).fill("motdepasse1");
  await p.waitForTimeout(300);
  await p.getByText("Changer mon mot de passe").click();
  await p.waitForTimeout(700);
  const envoye = await p.evaluate(() => window.__MAJ_USER || null);
  essai("le nouveau mot de passe part vers Supabase",
        envoye && envoye.password === "motdepasse1", JSON.stringify(envoye));
  t = await p.evaluate(() => document.body.innerText);
  await p.screenshot({ path: path.join(SORTIE, "2-fait.png") });
  essai("le changement est confirmé à l'écran", t.includes("Mot de passe changé"));

  const err = await p.evaluate(() => window.__ERREURS || []);
  essai("aucune erreur JavaScript", err.length === 0, err.join(" | "));

  await nav.close(); srv.kill();
  if (echecs) { console.error("\n" + echecs + " échec(s)."); process.exit(1); }
  console.log("\nMon mot de passe : tout passe.");
})();
