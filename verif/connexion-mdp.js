/* L'écran de connexion par mot de passe : ce qu'il envoie à Supabase,
   et ce qu'il dit quand ça refuse. */
const fs = require("fs");
const path = require("path");
const { chromium } = require("playwright");

const RACINE = path.join(__dirname, "..");
const SORTIE = path.join(RACINE, "verif", "connexion");
const FAUX = fs.readFileSync(path.join(__dirname, "faux-supabase.js"), "utf8");
const PORT = 8142;
const BASE = "http://127.0.0.1:" + PORT;

function preparer(jeu, nom) {
  let html = fs.readFileSync(path.join(RACINE, "dist", "blanc-boutique", "index.html"), "utf8");
  const a = html.lastIndexOf("<script>");
  html = html.slice(0, a) + "<script>window.__JEU = " + JSON.stringify(jeu) +
    ";</script>\n<script>" + FAUX + "</script>\n" + html.slice(a);
  const f = "p-" + nom + ".html";
  fs.writeFileSync(path.join(SORTIE, f), html);
  return f;
}

let echecs = 0;
const essai = (l, ok, d) => {
  if (!ok) echecs++;
  console.log((ok ? "  ok    " : "  ÉCHEC ") + l + (ok || !d ? "" : "\n          " + d));
};

const REGLAGES = { configure: true, secteur: "alimentaire", devise: "FC",
  marque: { nom: "Boutique Kinshasa", couleur: "#2563EB", logo: null } };

(async () => {
  fs.rmSync(SORTIE, { recursive: true, force: true });
  fs.mkdirSync(SORTIE, { recursive: true });
  const serveur = require("child_process").spawn(
    "python3", ["-m", "http.server", String(PORT), "--bind", "127.0.0.1", "--directory", SORTIE],
    { stdio: "ignore" });
  await new Promise((r) => setTimeout(r, 800));
  const nav = await chromium.launch();

  const ouvrir = async (jeu, nom) => {
    const page = await nav.newPage({ viewport: { width: 414, height: 896 }, deviceScaleFactor: 2 });
    await page.goto(BASE + "/" + preparer(jeu, nom));
    await page.waitForTimeout(1500);
    return page;
  };
  const txt = (p) => p.evaluate(() => document.body.innerText);

  // --------------------------------------------- l'écran par défaut
  {
    const page = await ouvrir({ session: false, reglages: REGLAGES }, "vide");
    const t = await txt(page);
    await page.screenshot({ path: path.join(SORTIE, "1-mot-de-passe.png") });
    essai("le mot de passe est le chemin par défaut", t.includes("Mot de passe"));
    essai("aucun email n'est réclamé pour entrer", !t.includes("Recevoir mon code"));
    essai("la première connexion est proposée", t.includes("Première connexion"));
    essai("et il est dit qu'il n'y a rien à attendre",
          t.includes("Aucun email à attendre"));
    essai("le lien par email n'est pas mis en avant",
          !t.includes("Recevoir un lien"), "il doit être replié");

    const champs = await page.evaluate(() =>
      [...document.querySelectorAll("input")].map((i) => i.type));
    essai("il y a bien un champ mot de passe masqué", champs.includes("password"));
    await page.close();
  }

  // ------------------------------------- ce qui part vers Supabase
  {
    const page = await ouvrir({ session: false, reglages: REGLAGES }, "envoi");
    await page.locator("input[type=email]").fill("patron@maison.cd");
    await page.locator("input[type=password]").fill("motdepasse1");
    await page.getByText("Se connecter", { exact: true }).click();
    await page.waitForTimeout(700);
    const appel = await page.evaluate(() => window.__AUTH || null);
    essai("l'application appelle signInWithPassword",
          appel && appel.quoi === "signInWithPassword", JSON.stringify(appel));
    essai("avec l'adresse en minuscules et le mot de passe",
          appel && appel.email === "patron@maison.cd" && appel.password === "motdepasse1",
          JSON.stringify(appel));
    await page.close();
  }

  // ------------------------------------------- un refus est expliqué
  {
    const page = await ouvrir({ session: false, reglages: REGLAGES,
      refuserAuth: "Invalid login credentials" }, "refus");
    await page.locator("input[type=email]").fill("patron@maison.cd");
    await page.locator("input[type=password]").fill("mauvaisMDP1");
    await page.getByText("Se connecter", { exact: true }).click();
    await page.waitForTimeout(700);
    const t = await txt(page);
    await page.screenshot({ path: path.join(SORTIE, "2-refus.png") });
    essai("le refus est traduit en français",
          t.includes("Adresse ou mot de passe incorrect"));
    essai("et il oriente vers la création d'accès",
          t.includes("Créer mon accès"));
    await page.close();
  }

  // ------------------------- une autre erreur est rapportée telle quelle
  {
    const page = await ouvrir({ session: false, reglages: REGLAGES,
      refuserAuth: "Password should be at least 6 characters" }, "autre");
    await page.locator("input[type=email]").fill("patron@maison.cd");
    await page.locator("input[type=password]").fill("motdepasse1");
    await page.getByText("Se connecter", { exact: true }).click();
    await page.waitForTimeout(700);
    const t = await txt(page);
    essai("une erreur inattendue est citée mot pour mot",
          t.includes("Supabase répond") && t.includes("Password should be at least"));
    await page.close();
  }

  // ------------------------------------------ la création d'un accès
  {
    const page = await ouvrir({ session: false, reglages: REGLAGES }, "creation");
    await page.getByText("Première connexion ? Créer mon accès").click();
    await page.waitForTimeout(400);
    let t = await txt(page);
    essai("l'écran bascule en création", t.includes("Créer mon accès"));
    essai("il rappelle d'utiliser l'adresse de l'invitation",
          t.includes("adresse à laquelle tu as reçu l'invitation"));

    await page.locator("input[type=email]").fill("sophie@maison.cd");
    await page.locator("input[type=password]").fill("monmotdepasse");
    await page.getByText("Créer mon accès", { exact: true }).click();
    await page.waitForTimeout(700);
    const appel = await page.evaluate(() => window.__AUTH || null);
    essai("l'application appelle signUp", appel && appel.quoi === "signUp",
          JSON.stringify(appel));
    await page.screenshot({ path: path.join(SORTIE, "3-creation.png") });
    await page.close();
  }

  // --------- si Supabase exige une confirmation, on le dit clairement
  {
    const page = await ouvrir({ session: false, reglages: REGLAGES,
      inscriptionSansSession: true }, "confirmation");
    await page.getByText("Première connexion ? Créer mon accès").click();
    await page.waitForTimeout(300);
    await page.locator("input[type=email]").fill("sophie@maison.cd");
    await page.locator("input[type=password]").fill("monmotdepasse");
    await page.getByText("Créer mon accès", { exact: true }).click();
    await page.waitForTimeout(700);
    const t = await txt(page);
    await page.screenshot({ path: path.join(SORTIE, "4-confirmation.png") });
    essai("le réglage Supabase à changer est nommé",
          t.includes("Confirm email"), "il faut dire quoi décocher, et où");
    essai("et le chemin dans le tableau de bord aussi",
          t.includes("Authentication") && t.includes("Providers"));
    await page.close();
  }

  // ---------------------------- le lien reste accessible, mais replié
  {
    const page = await ouvrir({ session: false, reglages: REGLAGES }, "repli");
    await page.getByText("Autre moyen de se connecter").click();
    await page.waitForTimeout(300);
    await page.getByText("Recevoir un lien par email à la place").click();
    await page.waitForTimeout(400);
    const t = await txt(page);
    essai("le lien par email reste joignable en deux gestes",
          t.includes("Recevoir un lien"));
    essai("et on peut revenir au mot de passe",
          t.includes("Revenir au mot de passe"));
    await page.close();
  }

  const nav2 = await nav.newPage();
  const err = await nav2.evaluate(() => window.__ERREURS || []).catch(() => []);
  await nav2.close();

  await nav.close();
  serveur.kill();
  if (echecs) { console.error("\n" + echecs + " échec(s)."); process.exit(1); }
  console.log("\nConnexion par mot de passe : tout passe.");
})();
