# DiatomAtlas – kovamoszat-azonosító adatbázis

Egyfájlos (`index.html`), magyar nyelvű tudományos adatbázis kovamoszatokról (Bacillariophyta): fajprofilok, szűrés, mikroszkópos fényképek (nagyítható nézegető), interaktív 3D modellek (STL/OBJ), Supabase háttérrel, GitHub Pages-re telepítve.

- `index.html` – a teljes alkalmazás (HTML + CSS + JS)
- `supabase-setup.sql` – teljes adatbázis- és tárhely-beállítás (táblák, indexek, RLS, bucketek, demó adatok)

## Beállítás

1. **SQL futtatása:** Supabase → *SQL Editor* → *New query* → illeszd be a `supabase-setup.sql` teljes tartalmát → *Run*. (Újrafuttatható, adatot nem töröl.)
2. **Supabase URL és kulcs:** Supabase → *Project Settings → API*. Az `index.html` elején, a `KONFIGURÁCIÓ` blokkban írd be:
   - `SUPABASE_URL` ← *Project URL*
   - `SUPABASE_ANON_KEY` ← *anon / publishable* kulcs (**soha ne** a `service_role` kulcsot!)
3. **Első adminisztrátor:** Supabase → *Authentication → Users → Add user* (e-mail + jelszó, „Auto Confirm User" bepipálva). Ajánlott: *Authentication → Sign In / Providers* alatt kapcsold ki a nyilvános regisztrációt. Ezután a `supabase-setup.sql` 7. szakaszában írd át az e-mail címet, és futtasd le azt a blokkot (külön is futtatható).
4. **Első nemzetség:** az oldalon *Adminisztráció / Feltöltés* → bejelentkezés → *Új nemzetség* (név, család, rend, leírás, reprezentatív fénykép) → Mentés.
5. **Első faj:** *Új faj* → nemzetség kiválasztása, fajnév, szerző, morfológia, ökológia, elterjedés, ritkaság, leírás, hivatkozások → Létrehozás. Ismeretlen adatot hagyj „Ismeretlen"-en.
6. **Fényképek és 3D modellek:** a faj mentése után a szerkesztő oldal alján („Média"): képek feltöltése (több is, metaadatokkal; automatikus átméretezés és bélyegkép) és STL/OBJ modell feltöltése (max. 50 MB, Free csomag korlát).
7. **Publikálás (GitHub Pages):** repó → *Settings → Pages* → *Deploy from a branch* → `main` / `(root)` → Save. Cím: `https://<felhasználó>.github.io/DiatomAtlas/`.

Amíg a konfiguráció nincs kitöltve, az oldal **demó módban** fut (beépített példaadatok, mentés nélkül).

## Megjegyzések

- A példarekordok `demo` állapotúak; ökológiai adatuk szándékosan „ismeretlen", fényképük nincs.
- A Free csomag figyelése: az admin áttekintő oldal mutatja a tárhely- és adatbázis-használatot, 80% felett figyelmeztet.
- Három állapot különböztethető meg: ellenőrzött, felhasználói megfigyelés, demonstrációs.
