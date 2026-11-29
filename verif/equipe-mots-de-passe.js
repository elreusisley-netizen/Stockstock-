/* Le dépannage d'un mot de passe depuis Mon équipe. */
const fs = require("fs"), path = require("path"), cp = require("child_process");
const { chromium } = require("playwright");
const RACINE = path.join(__dirname, "..");
const SORTIE = path.join(RACINE, "verif", "equipe-mdp");
const FAUX = fs.readFileSync(path.join(__dirname, "faux-supabase.js"), "utf8");
const PORT = 8145;

const REGLAGES = { configure: true, secteur: "alimentaire", devise: "FC",
  marque: { nom: "Boutique Kinshasa", couleur: "#2563EB", logo: null } };
const MEMBRES = [
  { organisation_id: "org-essai", role: "admin", profil_id: "moi", actif: true,
    profils: { email: "patron@maison.cd", derniere_connexion: null } },
  { organisation_id: "org-essai", role: "vendeur", profil_id: "sophie", actif: true,
    profils: { email: "sophie@maison.cd", derniere_connexion: null } },
];
const jeu = { produits: [], articles: [], reglages: REGLAGES, role: "admin",
  email: "patron@maison.cd", membresEquipe: MEMBRES,
  acces: [{ profil_id: "moi", a_un_mot_de_passe: true },
          { profil_id: "sophie", a_un_mot_de_passe: false }] };

let echecs = 0;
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
  const p = await nav.newPage({ viewport: { width: 414, height: 896 }, deviceScaleFactor: 2 });
  await p.goto("http://127.0.0.1:" + PORT + "/");
  await p.waitForTimeout(1600);
  await p.getByText("Réglages", { exact: true }).last().click();
  await p.waitForTimeout(800);

  let t = await p.evaluate(() => document.body.innerText);
  await p.screenshot({ path: path.join(SORTIE, "1-equipe.png") });
  essai("celui qui ne peut pas entrer est signalé",
        t.includes("ne peut pas encore se connecter"));
  essai("et pas celui qui le peut",
        (t.match(/ne peut pas encore se connecter/g) || []).length === 1);

  await p.locator("button[aria-label='Gérer l\\'accès de sophie@maison.cd']").click();
  await p.waitForTimeout(600);
  t = await p.evaluate(() => document.body.innerText);
  essai("l'action existe dans la fiche", t.includes("Définir un mot de passe"));

  await p.getByText("Définir un mot de passe", { exact: true }).click();
  await p.waitForTimeout(600);
  t = await p.evaluate(() => document.body.innerText);
  await p.screenshot({ path: path.join(SORTIE, "2-poser.png") });
  essai("l'adresse concernée est rappelée", t.includes("sophie@maison.cd"));
  essai("l'absence de réinitialisation par email est dite",
        t.includes("pas de réinitialisation par email"));

  const propose = await p.evaluate(() => {
    const i = [...document.querySelectorAll("input")].find((x) => x.type === "text" && x.value);
    return i ? i.value : null;
  });
  essai("un mot de passe est proposé d'avance", !!propose && propose.length >= 8, propose);
  essai("il est prononçable, pour être dicté", /^[a-z]+-\d\d$/.test(propose || ""), propose);

  await p.getByText("En proposer un autre").click();
  await p.waitForTimeout(300);
  const autre = await p.evaluate(() => {
    const i = [...document.querySelectorAll("input")].find((x) => x.type === "text" && x.value);
    return i ? i.value : null;
  });
  essai("on peut en demander un autre", autre !== propose, propose + " / " + autre);

  await p.getByText("Définir ce mot de passe").click();
  await p.waitForTimeout(700);
  const envoye = await p.evaluate(() => window.__MDP_POSE || null);
  essai("la demande part vers la base",
        envoye && envoye.p_profil === "sophie" && envoye.p_mdp === autre,
        JSON.stringify(envoye));

  t = await p.evaluate(() => document.body.innerText);
  await p.screenshot({ path: path.join(SORTIE, "3-fait.png") });
  essai("le mot de passe est affiché pour être transmis", t.includes(autre));
  essai("et on dit quoi en faire", t.includes("de vive voix")
        && t.includes("J'ai déjà un accès"));
  essai("et qu'elle pourra le changer", t.includes("Réglages → Mon mot de passe"));

  const err = await p.evaluate(() => window.__ERREURS || []);
  essai("aucune erreur JavaScript", err.length === 0, err.join(" | "));

  await nav.close(); srv.kill();
  if (echecs) { console.error("\n" + echecs + " échec(s)."); process.exit(1); }
  console.log("\nDépannage de mot de passe : tout passe.");
})();
