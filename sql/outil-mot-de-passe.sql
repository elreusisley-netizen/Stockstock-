-- =====================================================================
--  Poser un mot de passe sur un compte existant
--
--  À exécuter dans l'éditeur SQL de Supabase, par le propriétaire du
--  projet. Ce n'est pas une migration : rien n'est ajouté au schéma,
--  on ne fait que renseigner le mot de passe d'un compte déjà créé.
--
--  Pourquoi c'est nécessaire. Les comptes nés du lien magique n'ont
--  jamais eu de mot de passe. « Mot de passe oublié » passerait par un
--  email, et c'est précisément ce qui ne fonctionne pas. Le
--  propriétaire du projet peut donc le poser lui-même, une fois.
--
--  Ensuite, chacun pourra le changer depuis l'application.
--
--  REMPLACE les deux valeurs ci-dessous avant d'exécuter.
-- =====================================================================

do $$
declare
  v_email text := 'ilantgv33@gmail.com';      -- <<< ton adresse
  v_mdp   text := 'A-CHOISIR';                -- <<< au moins 8 caractères
  v_id    uuid;
begin
  if v_mdp = 'A-CHOISIR' or length(v_mdp) < 8 then
    raise exception 'Choisis un vrai mot de passe de 8 caractères au moins.';
  end if;

  select id into v_id from auth.users where lower(email) = lower(v_email);
  if v_id is null then
    raise exception 'Aucun compte avec l''adresse %. Vérifie l''orthographe.', v_email;
  end if;

  update auth.users
     set encrypted_password = extensions.crypt(v_mdp, extensions.gen_salt('bf')),
         --  Un compte né d'un lien magique peut n'avoir jamais été
         --  « confirmé » : sans cela, la connexion par mot de passe est
         --  refusée.
         email_confirmed_at = coalesce(email_confirmed_at, now()),
         updated_at = now()
   where id = v_id;

  raise notice 'Mot de passe posé pour % (compte %).', v_email, v_id;
end $$;

-- ------------------------------------------------------------ contrôle
select 'mot de passe posé' as resultat,
       email,
       (encrypted_password is not null and encrypted_password <> '') as a_un_mot_de_passe,
       (email_confirmed_at is not null) as confirme
  from auth.users
 where lower(email) = lower('ilantgv33@gmail.com');   -- <<< la même adresse
