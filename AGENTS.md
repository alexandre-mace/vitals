# Vitals

App de barre des menus qui affiche CPU, mémoire et température en un seul élément, en
remplacement de Stats qui en prenait trois. Un seul fichier Swift (`Sources/main.swift`), sans
projet Xcode, sur le même modèle que `~/dev/alex/backpack`.

- **L'affichage** : trois lignes empilées, C pour le CPU, R pour la RAM, T pour la température
  du cœur le plus chaud, rafraîchies toutes les 2 secondes. Image modèle à largeur fixe, pour que l'élément ne bouge pas.
  Le clic donne le détail : mémoire en Go, température de la batterie.
- **Les mesures suivent Stats**, vérifié côte à côte : la RAM avec la même formule (actives,
  inactives, spéculatives, câblées et compressées, moins purgeables et externes), la
  température comme le maximum des clés SMC `Tp*` et `Te*` (cœurs performance et efficacité),
  la batterie avec la clé `TB0T`.
- **AppleSMC** se lit sans droits administrateur, mais Apple ne le documente pas : la structure
  `SMCKeyData_t` fait 80 octets, et Swift n'ajoute pas les octets de remplissage d'une structure
  imbriquée, d'où le `pad` explicite de `KeyInfo`.
- **Construire** : `./build-app.sh` (dans `build/`) ou `./build-app.sh --install`
  (copie dans `/Applications` et relance).
