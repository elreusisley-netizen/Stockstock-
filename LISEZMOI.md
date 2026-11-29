# GoStock

Outil de gestion de stock, de ventes et de caisse pour un commerce à
plusieurs boutiques et plusieurs vendeurs.

## Ce que contient ce dépôt

| Chemin | Ce que c'est |
|---|---|
| `index.html` + `sw.js` | **L'application en service**, reliée à la base Supabase de l'enseigne. C'est ce que GitHub Pages publie. |
| `modele/` | La même application, **sans base renseignée**. C'est le modèle à reprendre pour un nouveau client : il suffit d'y écrire l'adresse et la clé publiable de son projet Supabase. |
| `sql/installation.sql` | Le script d'installation complet, pour une base neuve. |
| `sql/migration-*.sql` | Les migrations, dans l'ordre, pour une base déjà en service. |
| `verif/` | Les essais : 240 en base, exécutés contre `installation.sql` seul. |

**Les deux fichiers vont ensemble.** Sans `sw.js` à côté d'`index.html`,
tout fonctionne sauf l'ouverture de l'application sans réseau.

## Installer un nouveau client

1. Créer un projet Supabase, exécuter `sql/installation.sql` dans son
   éditeur SQL. La dernière ligne doit afficher 14 tables, 33 fonctions,
   2 vues.
2. Dans Supabase, *Authentication → URL Configuration*, renseigner
   l'adresse où l'application sera publiée.
3. Copier `modele/index.html` et `modele/sw.js`, et remplacer dans le
   premier les deux mentions `A-REMPLIR` par l'adresse du projet
   Supabase et sa clé **publiable** (`sb_publishable_…`).
4. Publier les deux fichiers côte à côte.
5. La première personne qui se connecte devient propriétaire de
   l'espace, et ne peut plus en être retirée.

La clé publiable est faite pour être publique : toutes les tables sont
protégées par des politiques de sécurité au niveau des lignes, et la
table des articles est fermée aux vendeurs, qui passent par une vue
sans les colonnes de coût. Ne jamais mettre la clé *secrète* ici.

## Base déjà en service

Exécuter les migrations qui manquent, dans l'ordre. Chacune est
rejouable : la relancer sur une base à jour ne casse rien et affiche sa
ligne de contrôle.
