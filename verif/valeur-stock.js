/* Les deux valeurs du stock : au prix d'achat, au prix de vente. */
const fs = require("fs"), path = require("path"), cp = require("child_process");
const { chromium } = require("playwright");
const RACINE = path.join(__dirname, "..");
const SORTIE = path.join(RACINE, "verif", "valeur-stock");
const FAUX = fs.readFileSync(path.join(__dirname, "faux-supabase.js"), "utf8");
const PORT = 8146;

const REGLAGES = { configure: true, secteur: "alimentaire", devise: "FC",
  marque: { nom: "Boutique Kinshasa", couleur: "#2563EB", logo: null } };

/* Riz : 4 en rayon, coût 20 000, vendu 50 000  -> achat 80 000, vente 200 000
   Huile : 2 en rayon, coût 12 000, SANS prix de vente -> achat 24 000, vente 0
   Un article déjà vendu ne compte dans aucun des deux. */
const produits = [
  { id: "p1", nom: "Riz parfumé", echelle: "poids", prix_vente: 50000 },
  { id: "p2", nom: "Huile de palme", echelle: "volume", prix_vente: null },
];
const art = (id, p, statut, extra) => Object.assign({
  id, produit_id: p, couleur: "", taille: "1 kg", statut,
  cout: p === "p1" ? 20000 : 12000, frais_achat: 0, frais_vente: 0, prix: null,
  date_achat: "2026-11-01", cree_le: "2026-11-01T10:00:00Z" }, extra || {});
const articles = [
  art("a1", "p1", "stock"), art("a2", "p1", "stock"), art("a3", "p1", "stock"),
  art("a4", "p1", "reserve", { reservation_id: "R1" }),
  art("a5", "p2", "stock"), art("a6", "p2", "stock"),
  art("a7", "p1", "vendu", { prix: 50000, date_vente: "2026-11-20" }),
];
const jeu = { produits, articles, reglages: REGLAGES, role: "admin",
  email: "patron@maison.cd" };

let echecs = 0;
const norm = (x) => x.replace(/[   ]/g, " ");
const essai = (l, ok, d) => { if (!ok) echecs++;
  console.log((ok ? "  ok    " : "  ÉCHEC ") + l + (ok || !d ? "" : "\n          " + d)); };

(async () => {
  fs.rmSync(SORTIE, { recursive: true, force: true });
  fs.mkdirSync(SORTIE, { recursive: true });
  let html = fs.readFileSync(path.join(RACINE, "dist", "blanc-boutique", "index.html"), "utf8");
  const a = html.lastIndexOf("<script>");
  html = html.slice(0, a) + "<script>window.__JEU=" + JSON.stringify(jeu) +
    ";</script>\n<script>" + FAUX + "</script>\n" + html.slice(a);
  fs.writeFileSync(path.join(SORTIE, "index.html"), html);
  const srv = cp.spawn("python3", ["-m", "http.server", String(PORT), "--bind", "127.0.0.1",
    "--directory", SORTIE], { stdio: "ignore" });
  await new Promise((r) => setTimeout(r, 800));
  const nav = await chromium.launch();
  const p = await nav.newPage({ viewport: { width: 414, height: 1000 }, deviceScaleFactor: 2 });
  await p.goto("http://127.0.0.1:" + PORT + "/");
  await p.waitForTimeout(1700);
  const t = norm(await p.evaluate(() => document.body.innerText));
  await p.screenshot({ path: path.join(SORTIE, "1-accueil.png") });

  essai("« Valeur du stock » a disparu", !t.includes("Valeur du stock"),
        "c'était le libellé ambigu");
  essai("le prix d'achat a sa carte", t.includes("Valeur d'achat"));
  essai("le prix de vente a la sienne", t.includes("Valeur de revente"));

  // 4 riz × 20 000 + 2 huiles × 12 000 = 104 000
  essai("le coût d'achat compte le stock ET le réservé", t.includes("104 000 FC"),
        "4×20 000 + 2×12 000");
  // 4 riz × 50 000 ; l'huile n'a pas de prix de vente
  essai("le prix de vente ne compte que ce qui a un tarif", t.includes("200 000 FC"),
        "4×50 000, les huiles sont écartées");
  essai("l'article vendu n'est dans aucun des deux",
        !t.includes("124 000") && !t.includes("250 000"));
  essai("le nombre d'articles en rayon est dit", t.includes("6 articles en rayon"));
  essai("les articles sans prix de vente sont signalés",
        t.includes("2 sans prix de vente"),
        "sinon le total paraît faux sans qu'on sache pourquoi");

  // l'explication au clic
  await p.getByText("Valeur de revente").click();
  await p.waitForTimeout(600);
  const t2 = norm(await p.evaluate(() => document.body.innerText));
  await p.screenshot({ path: path.join(SORTIE, "2-formule.png") });
  essai("l'explication dit d'où vient le chiffre",
        t2.includes("prix du catalogue"));
  essai("et pourquoi certains articles manquent",
        t2.includes("ne sont pas comptés"));

  const err = await p.evaluate(() => window.__ERREURS || []);
  essai("aucune erreur JavaScript", err.length === 0, err.join(" | "));

  await nav.close(); srv.kill();
  if (echecs) { console.error("\n" + echecs + " échec(s)."); process.exit(1); }
  console.log("\nValeur du stock : tout passe.");
})();
