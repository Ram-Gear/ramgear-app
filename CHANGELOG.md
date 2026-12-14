# Changelog – Industrial Gearbox Data (Ram-Gear Manufacturing Incorporated)

The revision number lives in `js/version.js` (see README › *Revision number*).

## Rev 1.12.1 – 2026-12-14 (build 2026-12-14.4) – fix: blank QR code on the Set up Authenticator screen

- **Fixed:** on some tablets the QR code on **Set up Authenticator** showed as an empty space. It was an inline SVG sized by CSS (`min()`, flex, `height:auto`), which several tablet browsers collapse to nothing. It is now a fixed 320 × 320 picture (SVG data URL, with a GIF fallback), tried with error correction M, then L.
- **Safer:** if the QR code cannot be drawn or shown for any reason, the screen says so and opens **setup key** by itself, so setup can always be finished by typing the key. The setup key was never affected.
- No database or rg-admin change: only app files (index/app.js/app.css/version).
- Tested on a local copy only: the QR shown on screen is read back from a screenshot and must decode to the otpauth address; a forced QR failure still shows the setup key; all earlier suites re-run.

## Rev 1.12 – 2026-12-14 (build 2026-12-14.3) – approve tablets with Google Authenticator

- **New:** an Admin can link Google Authenticator (any RFC 6238 app) under **Admin › Connection requests › Authenticator app** › **Set up Authenticator**: a QR code (`otpauth://totp/Ram-Gear%20QC:<username>?…&issuer=Ram-Gear%20QC`), a **Can't scan? Show setup key** toggle, and a **Verify** box – the setup counts only after one correct code. **Set up on a new phone**, **Turn off (reset)**, and **Reset (lost phone)** for other Admins. Admin password/PIN is asked again before setup and reset.
- **Tablet side:** a tablet that is **Waiting for approval** can type the code the Admin's phone shows right now; the cloud approves it at once. **Issue code**, the e-mailed first-Admin code and the SQL recovery work as before.
- **Server-enforced** (migration `006_totp_approval.sql`, undo `_down`; rg-admin `conn_totp_*` actions): this is the `totp` method 005 reserved in `join_codes.method` / `rg_check_code`. HMAC-SHA-1, 6 digits, 30 s, ±1 step; each code (time step) works once per Admin (replay refused, also when two tablets try it at the same moment); the existing 10-a-minute / 60-a-day limits per tablet and account, plus 60 Authenticator tries a minute company-wide and 5 setup tries a minute. The secret is kept only in `approval_totp` (no table rights for any role, read only by SECURITY DEFINER functions) and is shown once, during setup. Setup, reset, approvals and refused re-used codes go to the audit log, never the secret. Disabling or demoting an Admin retires their Authenticator.
- QR codes are drawn offline by the vendored `vendor/qrcode-generator.js` (MIT); no CDN.
- Tested on a local copy only (Postgres 17 + PostgREST + rg-admin in Deno with local sign-in/storage/e-mail stand-ins), using only test secrets: 65 new Authenticator server checks, the existing 104 + 15 server tests and 36 browser checks, plus a browser run of setup and approval. Nothing was run against the live project.

## Rev 1.11 – 2026-12-14 (build 2026-12-14.2) – tablets must be approved before they get company data

- **New:** connecting a tablet to the company cloud (first-run **Connect to company cloud**, or Admin › Cloud sync › **Connect this tablet**) now needs an Admin's approval. The tablet shows **Waiting for approval** (code box, Check again, Cancel). Admins see **Admin › Connection requests** (badge on the ☁ button), tap **Issue code** (6 digits, shown once with Copy, single use, 10 minutes, 5 wrong tries cancel it) and pass it on themselves. The owner gets an e-mail notice (who, which tablet, when, IP; never a code) when the Resend secrets are set.
- **Enforced by the database, not just the app:** each tablet sends its own random device key (header `x-rg-device`); `is_member()`, `is_admin()` and `can_edit()` (so every QC table, form check-out and the photo/PDF bucket) also require that key to be approved, not revoked and not banned. Migration `005_connection_approval.sql` (undo: `_down`), rg-admin function updated. Cardfile and Change Gear are gated only when switched on in `rg_gate` (default off until those apps send the header).
- **Bans:** by account/username, e-mail, Tablet ID or device (IP optional); refused even with a valid code, waiting requests auto-denied, generic message only. **Banned** list with Unban, **Approved tablets** list with Revoke. Everything is written to the audit log.
- **Bootstrap / recovery:** when an Admin asks and no Admin tablet is approved yet, the code is e-mailed to the owner (NOTIFY_EMAIL) instead. Recovery from the SQL editor: `select public.rg_recover_approve('<username>');`.
- After this update every tablet asks for approval once (☁ **Needs approval** – tap it). The local-only first run (no cloud) is unchanged.
- Tested on a local copy only (Postgres 17 + PostgREST + the rg-admin function in Deno, local sign-in/storage/e-mail stand-ins): 104 + 15 server tests and 36 browser checks passed. Nothing was run against the live project.

## Rev 1.10.6 – 2026-12-14 (build 2026-12-14.1) – first-run "Connect to company cloud" can no longer hang

- **Bug:** on a new tablet, **Connect to company cloud** signed in, then showed "Connecting… Working… keep this screen open" and never moved on; a manual browser refresh reached the sign-in screen. **Cause:** the join downloads the whole company (accounts, customers, jobs, then every photo and PDF, one after another) behind a screen with no progress, no time limit and no Cancel. The user accounts arrive first and are saved on the tablet, so when any one request stalled (weak Wi-Fi, a photo download that never answered) the screen waited forever, and a refresh then found accounts on the tablet and showed the sign-in screen with the rest half-downloaded. A stalled request also kept the sync marked as running, so later syncs just waited on it.
- **Fix:** every cloud request now has a time limit (60 s; 120 s for a photo or PDF download) and fails with a clear message. The Connecting screen shows what it is doing ("Downloading photos and PDFs 12 of 250…"), has **Cancel** and **Continue in background** (opens the app as soon as the accounts are on the tablet; the rest keeps downloading and the cloud chip shows it), gives up by itself after 150 s without progress, and is always closed, whether the join succeeds, fails, is cancelled or stalls.
- Any failure shows **Could not connect** with the reason and **Retry** (carries on where it stopped, nothing to retype) or **Back**. Back and Cancel clear what the failed join had downloaded (only on a tablet that had no users, customers or jobs when it started), so the first-run screen starts clean. A wrong username or password goes back to the sign-in form with the message, as before.
- After a successful join the app signs in and opens the home screen by itself. Existing tablets (Admin › Cloud sync › Connect / Re-upload) get the same request time limits.
- Tested in headless Chromium against a local mock of the cloud (no live project): normal join, 120-photo join with progress, a download that never answers, Retry, Cancel, Continue in background, no-progress stall, wrong password, plain first-run admin, existing-tablet connect.

## Rev 1.10.5 – 2026-11-19 (build 2026-11-19.1) – photo gallery navigation

- Tapping a form photo still opens the same full-size viewer (close button, caption and label). When a form (or the job folder) has more than one photo, the viewer now has previous and next arrows, a counter such as **3 / 12**, left/right swipe, and the keyboard arrow keys, so you can go through all photos on that screen in order without closing the viewer. Arrows are hidden at the first and last photo; a single photo has no arrows.
- Same viewer on Teardown Evaluation, Assembly Verification, section and part photo lists, and Job photos. Arrow buttons are 72 px and use the teal look (`#2E7386`, hover `#245E6E`, focus `#9FD3E1`).
- The viewer now shows the current caption (from the thumbnail field or the saved record) instead of a stale copy taken when the form was last filled in.

## Rev 1.10.4 – 2026-10-16 (build 2026-10-16.1) – App Hub look

- Restyled to match the Ram-Gear App Hub: header gradient `#2b3d47 → #1d2b33` with white text, a 46 px app icon, 6 px teal `#2e7386` bottom rule and 72 px minimum height. Buttons and accents teal `#2E7386`, hover `#245E6E`, focus ring `#9FD3E1` with a dark inner edge so it stays visible on white. Page background stays `#EAF7EA`; cards and inputs stay white. Same look in help.html (whose page background is now `#EAF7EA` too).
- Contrast: the old light accent `#4396AC` (3.1:1 on the page) is no longer used for text, borders or the role tag (role tag now white on teal, 5.4:1). `#6E767E` is only used for borders and as a fill behind white text (4.8:1). WCAG AA checked in Chromium and Firefox.

## Rev 1.10.3 – 2026-10-15 (build 2026-10-15.3) – fuller help guide, practice boxes, Ask Grok reads the guide

- **help.html** reviewed and extended: *What the app does*, *The screens, one by one* (sign-in, top bar, home, customer, job folder, forms, photos, finalize, Parts Summary, backup/restore, cloud sync, Admin › Users with QC / Card file / Change Gear roles, Ask Grok), *Common tasks, step by step* and *Troubleshooting*. No customer data, keys, setup codes or credentials.
- **Try it** practice boxes in the guide (phone format, gearbox type / planetary stages, shim Replace / Reuse, Parts Summary totals). They run only in the page with the app's own `js/phone.js` and `js/parts.js`, use made-up sample data, and show Correct / Incorrect with the reason. No network, no storage. Work offline (cached by the service worker).
- **Ask Grok about this** link on every help section (section-specific question that asks Grok to read the guide first).
- The app's **Ask Grok** links (top bar, sign-in) now ask Grok to read https://ram-gear.github.io/ramgear-app/help.html first. Help stays linked from the top bar and the sign-in screen.
- Tests: `e2e_help2.py`, `e2e_askgrok.py` (Chromium + Firefox).

## Rev 1.10.2 – 2026-10-15 (build 2026-10-15.2) – light green page background

- Page background behind the cards is now light green `#EAF7EA` (was grey `#E8EAED`). Cards, inputs and text areas stay white; the sign-in screen background is unchanged; Ask Grok kept.
- Contrast checked (WCAG AA) for all text drawn directly on the page background: lowest ratio 4.85:1 (link colour); body text 12.6:1, muted text 7.1:1. Test: `e2e_bg.py` (Chromium + Firefox).

## Rev 1.10.1 – 2026-10-15 (build 2026-10-15.1) – Ask Grok help link

- **Ask Grok** link next to Help in the top bar and on the sign-in screen: opens grok.com in a new tab (`target=_blank`, `rel=noopener noreferrer`) with a fixed question about how to use the app. The link is static: no customer, user or job data is included. Test: `e2e_askgrok.py`.

## Rev 1.10 – 2026-10-13 (build 2026-10-13.3) – Change Gear role and tables

- New per-member **Change Gear role** (`members.changegear_role`: none / viewer / admin, default viewer). Admin › Users shows a *Change Gear role* selector and a Change Gear column; a new user created as QC Admin defaults to Change Gear Admin.
- Database: migration `supabase/migrations/004_changegear.sql` (rollback `004_changegear_down.sql`, which drops the Change Gear tables). Tables `cg_machines`, `cg_gear_sets`, `cg_presets`; helpers `cg_role()`, `cg_can_view()`, `cg_can_edit()`, `cg_can_delete()`. Read needs viewer or admin; add/edit/delete needs admin. QC Admin members were set to Change Gear admin.
- `rg-admin` accepts and stores `changegear_role`.
- Tests (mock + local Postgres only): `sql/test_cg.mjs`, `e2e_viewer.py` (role selectors).

## Rev 1.9 – 2026-10-13 (build 2026-10-13.2) – Viewer role; separate card file role

- New QC role **Viewer – view only, no changes**: sign in, browse, view photos and View card, open/download PDFs and zips, make a local backup. No create/edit/delete, finalize, reopen, restore or user management. Edit controls are hidden, forms open read-only, and every local write path is guarded (`RG_READONLY`). A Viewer's tablet never pushes data changes (only the audit log and the tablet heartbeat), so sync cannot loop on refused writes.
- **Roles per app:** `members.role` stays the QC role (admin / technician / viewer); new `members.card_role` (none / viewer / editor / admin, default editor) for the Cardfile app. The Users edit dialog shows a *QC role* and a *Card file role* selector.
- Database: migration `supabase/migrations/003_roles.sql` (rollback `003_roles_down.sql`). New helpers `can_edit()`, `card_role()`, `card_can_view()`, `card_can_edit()`, `card_can_delete()`. QC data tables and storage need `can_edit()` to insert/update/delete (read stays any member); `checkout_form` refuses viewers. customer_cards: view needs card role ≠ none, add/edit needs editor+, soft delete (deleted_at) or delete needs card admin. Cards are still created by the customer trigger for every user.
- `rg-admin` Edge Function accepts and stores role `viewer` and `card_role`.
- Tests (mock + local Postgres only): `e2e_viewer.py`, `sql/test_roles.mjs`.

## Rev 1.8 – 2026-10-13 (build 2026-10-13.1) – customer cards (View card, Find in card file)

- **Customer cards** shared with the Cardfile app: database table `customer_cards` (migration `supabase/migrations/002_customer_cards.sql`, applied to the live project 2026-10-13; rollback `002_customer_cards_down.sql`). A trigger on `customers` keeps one card per customer (title = name, max 39 characters; plain-text body: Contact, Phone XXX-XXX-XXXX, Email, Address, Notes) from every tablet and from offline sync. Deleting a customer keeps the card and unlinks it. The card sync is fail-safe: it can never block a customer save.
- **View card** on the customer screen: shows the card from the cloud when online (including Cardfile notes), otherwise generated on the tablet with the same formatter (`js/card.js`).
- **Find in card file** on *New customer*: search as you type (2+ characters, online and signed in); unlinked cards first, cards already linked are greyed out. Picking a card fills in name, contact, phone, email, address and notes (also from free-text cards); everything stays editable. On save the card is linked to the new customer, never duplicated. Saved offline: linked automatically at the next sync. If another tablet linked the card first, you get a warning and the customer gets its own card.
- Tests (mock + local Postgres only): `e2e_cards.py`, `e2e_cardlink.py`, `sql/test_customer_cards.mjs`.

## Rev 1.7.2 – 2026-10-05 (build 2026-10-05.2) – job photos load; no empty photo pages

- **Job photos** in the Teardown / Assembly PDF: each image is embedded before any page is created (JPEG → PNG → canvas re-encode to JPEG). Unreadable blobs fall back to the thumbnail when needed. Pages are only added for photos that actually loaded — no more blank pages reserved for missing images.
- **Empty photo pages removed:** L. Teardown photos / Additional photos no longer print a placeholder page when there are no photos ("No teardown photos were added." is gone). Section photo groups with zero photos are skipped.
- Section photo groups that share an insertion point still pack onto the same page when they fit.
- Oil / section placement from Rev 1.7.1 unchanged. Re-finalize (or export a new draft) to refresh existing final PDFs.

## Rev 1.7.1 – 2026-10-05 (build 2026-10-05.1) – oil photos in the oil group

- Fix: section photos (especially **C. Oil condition**) could print under the wrong group (often L. Teardown photos) when the gallery picker used a stale photo target on tablets.
  - Gallery is now a button that arms the section scope before opening the file picker; the scope is also stamped on the file input and set on pointerdown on the photo panel.
  - PDF / app grouping accepts scope aliases (`oil`, `lube`, `Oil condition`, full section title, component name) and will place by label when the stored scope is unknown or only the catch-all.
- Same fix covers bearings, seals, shafts (component scopes) and assembly **Lubrication and run-in** (`lube` / `oil` aliases).
- Existing photos already saved under the correct scope are unchanged. Photos saved under a wrong scope but with the oil section's label (or an `oil` / `Oil condition` alias scope) now show and print under Oil condition. Photos that landed in L with an L label still need to be deleted and re-added under **Section photos** for C. Oil condition; then re-finalize (or download a new draft) so the printed report updates.
- Regression test: `e2e_oilphotos.py` (Chromium + Firefox, mock only).

## Rev 1.7 – 2026-10-02 (build 2026-10-02.4) – Parts Summary

- New **Parts Summary** per gearbox (all types, including Planetary), built automatically from the Teardown Evaluation and the shim Replace / Reuse choices of both forms:
  - **Parts to replace**: every component marked Replace and planet gears marked Replace, with part / description, location (shaft / stage / end), qty needed, part no. (bearing cone / cup P/N, seal P/N) and failure mode / notes (the findings). A separate **Parts to repair** list.
  - **Shim packs to replace**: per shaft, the Assembly Verification choice if made, otherwise the Teardown's as-found choice.
  - **Totals by type**: bearings by type (e.g. "Tapered roller bearing – 4"), seals, gaskets / O-rings, shim packs.
  - **Job roll-up** across all gearboxes, with totals and the same part merged.
- Optional component fields **Qty needed** and (bearings) **Bearing type**, for the Parts Summary only (not printed on the form templates; not required to finalize). Default qty: 1, 2 for a shaft's bearing pair, per planet for planet bearings / pins (1) and thrust washers (2). If the number of planets is empty, 3 is assumed and noted. Bearings with cone / cup fields default to Tapered roller bearing. Named "Other component" rows are grouped by their name (bearing / seal / gasket / O-ring).
- App: **Parts Summary** card and view in the job folder. It updates live from the drafts and is labeled DRAFT until that gearbox's Teardown Evaluation is finalized (then FINAL).
- PDF (Ram-Gear header, job / customer / WO / gearbox, Tablet ID, app rev):
  - Added at the end of the final Teardown PDF.
  - In the combined job PDF after each gearbox's teardown sections (no duplicate), with the job roll-up at the end.
  - On its own with **Download Parts Summary**.
- Zip: `WO-…_Parts-Summary.pdf` and `WO-…_Parts-Summary.csv` (UTF-8, Excel-friendly) in the job folder.
- Tests: new `e2e_parts.py` (Chromium + Firefox, local / mock only).

## Rev 1.6.1 – 2026-10-02 (build 2026-10-02.3) – photos printed with their section

- PDF report (final, draft and combined): each section's photos now print **right after that section**, not grouped at the end.
  - They follow the template page where the section ends; a section that spans pages gets its photos after its last page.
  - Each group has a "Photos - C. Oil condition" heading and a grid of 3 photos per row (about 2.3 in wide, aspect ratio kept). The caption is under each photo, and a part's photos also show the part name.
  - A note line under each grid reads: "Full-size photos available in the Ram-Gear app / job export."
- **L. Teardown photos** stays for general teardown photos, now in the same grid. The Assembly Verification gets an **Additional photos** section at the end, both in the app and in the PDF.
- Photos whose section is unknown (for example after a gearbox type change) go to L (teardown) or Additional photos (assembly). This applies to camera and gallery photos alike.
- Job photos print at the end of each form, in the same grid. The old two-per-page photo pages are gone.
- App: a section's or part's photo panel opens by itself when it has photos, so its thumbnails show right there. Tap to view full size; deleting works as before.
- Zip: photos stay full size in each gearbox's `Photos/` folder, numbered in report order. File names start with the section, e.g. `03_Teardown-C_Oil-condition_Sample-jar.jpg` or `07_Assembly-1_Prep-and-inspection_<caption>.jpg`. `captions.tsv` lists the section (and part).
- All gearbox types. `forms.json` now carries each section's template page range (from `tools/layout/*.json`, written by the template builders); the templates themselves are unchanged.

## Rev 1.6 – 2026-10-02 (build 2026-10-02.2) – Planetary gearboxes and teardown photos

- New gearbox type **Planetary**, next to Single / Double / Triple reduction. Choosing Planetary also asks for the number of **planetary stages (1–4)**. Type and stage count are confirmed and locked together, per gearbox, like the other types. Changing either needs the Admin password/PIN, is written to the audit log ("Planetary 2-stage → Planetary 4-stage") and is refused once a form of that gearbox has been finalized.
- Planetary **Teardown Evaluation** and **Assembly Verification** with one section per planetary stage:
  - Tooth counts (sun, ring, planet) and number of planets.
  - Stage ratio calculated from the tooth counts (1 + Z ring / Z sun, read-only), plus the measured ratio.
  - Sun-planet and planet-ring backlash, sun float / axial play, carrier endplay and thrust washer thickness (measured / spec / OK).
  - Sun gear (teeth, wear, pitting, spline), each planet (condition, pin / shaft wear and fit, bearings / needle rollers, thrust washers), ring gear (internal teeth, housing fit, dowels / bolts), planet carrier (cracks, pin bores, carrier bearing, spline / output coupling) and the coupling between stages.
  - Planet rows above the number of planets entered are not required.
  - Input shaft and seal, output shaft, bearings and seals, housing, lubrication and the shim records (with Replace / Reuse).
  - Teardown keeps Reuse / Repair / Replace and the failure-mode / root-cause sections; failure modes add a Planetary line.
- PDFs: titles such as "Planetary Gearbox - 3-Stage Teardown and Repair Analysis". The header bar shows "Gearbox 1 of 2 | Planetary 3-stage", and the completion record shows "Type: Planetary 3-stage (3 planetary stages)". The combined PDF cover pages, the zip folders (`Gearbox 1 of 1 - Planetary 2-stage - SN …/`), the job summary and the Blank PDFs list (8 new templates) all follow.
- **Teardown photos** (all gearbox types): new last section **L. Teardown photos** in every Teardown Evaluation.
  - Uses the in-app camera or the gallery, and takes any number of photos.
  - Each photo has a caption, with suggestions (As received, Disassembled, component names…).
  - Optional; it is not needed to finalize.
  - The photos print with their captions in section L of the final and draft PDFs, two per page, and therefore in the combined PDF too. In the zip they go in that gearbox's `Photos/` folder.
  - Synced like other photos. Section, component and job photos are unchanged.
- Help page: Planetary type and teardown photos.
- Note: tablets still on an older revision show Planetary gearboxes and section-L photos correctly only after they update. This happens automatically on the next online launch.

## Rev 1.5.3 – 2026-10-02 (build 2026-10-02.1) – customer dialog and phone numbers

- New customer / Edit customer (same dialog): the single-line fields (name, contact, phone, email, address) now all have the same height on tablet, laptop and phone, with labels aligned above them; widths stay natural (contact and phone side by side, one column on a phone). Phone and email used to be smaller because they missed the app's field style. Address starts one line high and grows as you type; notes stays a larger multi-line box.
- Phone numbers are formatted as US numbers while typing: `XXX-XXX-XXXX`, digits only, max 10. Paste works (`+1 (555) 123-4567` becomes `555-123-4567`), Backspace/Delete next to a dash removes the digit beyond it, and the cursor stays where you were typing. The field opens the phone keypad (`inputmode=tel`). Customer phone is the only phone field in the app (forms and PDFs have none).
- Existing numbers are shown formatted in the customer list, customer file, Edit dialog and the job zip summary; the stored value is not changed unless you edit the number. Numbers that are not plain 10-digit US numbers (e.g. with an extension) are shown exactly as stored. The call link uses `tel:+1XXXXXXXXXX`.
- Fix: the customer search box now actually hides customers that don't match (cards stayed visible before); searching by phone digits works with or without dashes.

## Rev 1.5.2 – 2026-10-01 (build 2026-10-01.3) – shim Replace / Reuse

- Every shim record row now has a **Shim pack: Replace / Reuse** choice, for all reduction types (Single, Double, Triple):
  - Assembly Verification, Bearing shim record: one per shaft and end (DE / NDE).
  - Teardown Evaluation, As-found shim record: one per shaft.
- Single choice with large tap targets; picking one clears the other. Required for finalize as part of the row; N/A for the row still works as before.
- Printed in the shim tables of the PDF templates (new column), so it shows in draft, final and combined PDFs. All six templates and `forms.json` were regenerated; existing field names are unchanged.
- Existing jobs: the new choice starts blank, nothing else changes. Forms already finalized keep their saved PDFs; draft forms need the choice (or N/A) before finalizing.
- Synced with the rest of the form values.
- Fix: a long "Items marked N/A" list on the completion record now continues on another page ("Completion record (continued)") instead of being cut off at the bottom of the page.

## Rev 1.5.1 – 2026-10-01 (build 2026-10-01.2) – gearbox naming for every job

- Single-gearbox jobs now use the same gearbox naming and layout as jobs with several gearboxes:
  - PDF file names always carry the gearbox number, e.g. `WO-24-1187_Acme_Teardown-Evaluation_GB1_FINAL-rev1.pdf` (drafts too).
  - The combined job PDF is always grouped per gearbox, and each group starts with a gearbox cover page (type, manufacturer, model, serial number, form status).
  - The job zip always has one folder per gearbox, e.g. `Gearbox 1 of 1 - Double - SN 4471/`, with that gearbox's saved PDFs and photos. Job photos stay in `Photos/`; the old `Saved documents/` folder is no longer used.
  - The PDF photo pages and the document title name the gearbox ("Gearbox 1 of 1").
- PDFs already saved keep their original file names. The new names apply to PDFs created from now on and to new exports.

## Rev 1.5 – 2026-10-01 (build 2026-10-01.1) – gearboxes and reduction types

- **Reduction type per gearbox: Single, Double or Triple.** Choosing it is required when you create a job. You then confirm it in a second step (**Confirm … & lock**), and it is **locked** 🔒. Only an Admin can change it (password/PIN, recorded in the audit log), and only while none of that gearbox's forms has been finalized.
- **The forms follow the type** (new templates for each type, generated by `tools/make_assembly.py` / `tools/make_teardown.py`):
  - ratios: overall plus stage 1…N
  - shafts: Single = input + output; Double = input, intermediate, output; Triple = input, intermediate 1, intermediate 2, output
  - gears and pinions per stage, bearings and shims per shaft, 4-point backlash per gear mesh
  - the teardown component inventory, as-found measurements and dimensional checks match the shafts
  - titles read "Single/Double/Triple-Reduction Helical Gearbox …"
  - the Finalize completeness check uses the required items of that type
- **Several gearboxes per job.**
  - Each gearbox has its own type, manufacturer, model and serial number, and its own Teardown Evaluation and Assembly Verification (Teardown listed first).
  - **+ Add gearbox** in the job folder works until every form of the job is finalized. **Remove gearbox** needs Admin approval and is recorded in the audit log; its saved final PDFs are kept.
- **Gearbox labels everywhere:** "Gearbox 1 of 2 · Triple reduction · S/N …".
  - On the job folder, the job list (type tags), the form page and every PDF page (in the header bar), plus Gearbox/Reduction rows in the completion record.
  - File names get `_GB1`, `_GB2` for jobs with 2+ gearboxes.
  - The combined PDF is grouped per gearbox, with a cover page per gearbox. The zip has one folder per gearbox (`Gearbox 1 of 2 - Triple - SN …/`).
- **Existing jobs** become one **Double**-reduction gearbox, shown as "default for jobs before Rev 1.5". Nothing is lost: the Double forms keep the same field names.
- **Cloud sync:** gearboxes, types and type locks sync to every tablet; each gearbox's forms sync as separate forms. Two tablets can add a gearbox offline at the same time; after syncing, both have both gearboxes.
- **Blank PDFs** lists the Teardown Evaluation and Assembly Verification for each of the three types. The Help page has a new section, "Jobs, gearboxes & reduction type".
- Fix: a late field "change" event while leaving a form could try to save after the job had already been closed (console error, no data loss).

## Rev 1.4.1 – 2026-09-30 (build 2026-09-30.5) – cloud safety hotfix

- **Nothing on a device is ever deleted just because the cloud is missing it.** A record is removed locally only when another device explicitly deleted it and this device had synced exactly that version, with no local edits waiting. A local record with unsynced edits is kept and uploaded again.
- Before every sync the app checks that the cloud still knows the signed-in account. If the company cloud is empty (reset) or the account is gone or disabled, sync stops before uploading or downloading anything. The top bar then shows **☁ Cloud empty – re-upload needed**, **☁ Cloud account missing**, **☁ Cloud account disabled** or **☁ Sign in again** instead of a vague "Sync problem", and the Admin screen explains what to do.
- New Admin action **Admin › Cloud sync › Re-upload all data from this device**. It forgets which records were already synced and uploads everything on the device again: users, customers, jobs, forms, photos, PDFs and the audit log. If the cloud is empty, it first re-creates the cloud Admin, which needs the one-time setup code. It never deletes anything. A failed attempt leaves the device connected.
- Connecting a device (Admin › Cloud sync › Connect) now always uploads everything on it, even if it was connected before.
- Help page: new status rows and step-by-step recovery ("If the cloud lost its data").

## Rev 1.4 – 2026-09-30 (build 2026-09-30.4)

- New **Help** page (`help.html`) with a table of contents and numbered step-by-step instructions: before you start, set up the first tablet, add more tablets or a PC, Firefox settings, daily use and sync status, backups and restore, if browser data is cleared, and setting up for another shop.
- Open it from **Help** in the top bar (every user), **Help & setup guide** on the sign-in screen, or the link on the first-run setup screen. It opens in a new tab, shows the app revision, prints cleanly and works offline once the app has loaded once.
- Keyboard: pressing **Enter** in a dialog field now presses the dialog's main button (Create, Save, Approve…). Before, browsers pressed the first button, which was usually **Cancel**, or **Connect to company cloud** on the first-run screen. Enter on the sign-in screen signs in.
- Layout checked on laptop/desktop (1366×768, 1920×1080), tablet portrait/landscape (768×1024, 1280×800) and phone (390×844) in Chrome and Firefox. Content stays capped at 1100 px on wide screens.
  - On phones the top bar scrolls away instead of staying pinned (it took about a third of the screen), and its buttons are more compact.
  - The Help page's status table turns into cards on phones instead of running off the side.
- The "Saving… / Saved 9:44 AM" text in the form's top bar has a fixed width, so the buttons no longer shift while you click (in Firefox a click on **Finalize** could be lost).

## Rev 1.3 – 2026-09-30 (build 2026-09-30.3)

- Backup file names sort by date and time and show the revision and tablet: `ramgear-backup-2026-09-30-0858-Rev1.3-ShopTablet1.json` (local time, 24 h; the Tablet ID is reduced to letters, digits, `.`, `_` and `-`).
- **Save as…** in the backup dialog lets you choose the folder and name (Chrome/Edge, where the browser supports it). Firefox and other browsers keep **Download** (and **Share** where available).
- Restore accepts any backup file, including the old `ramgear-backup-YYYY-MM-DD.json` names. Cloud sync is unchanged.

## Rev 1.2 – 2026-09-30 (build 2026-09-30.2)

**Cloud sync (Supabase), offline-first**
- The tablet keeps working entirely offline, with IndexedDB as the primary store. When online and signed in, it pushes its changes and pulls everyone else's: users, customers, jobs, forms, photos, saved final PDFs and the audit log. Photos and PDFs go to a private storage bucket.
- The first sync of a tablet uploads everything already on it, including users (as hashes). Imported users get their cloud sign-in the first time they sign in online.
- New tablets: the setup screen has **Connect to company cloud**. Sign in with an existing username and PIN and everything downloads. This also recovers a tablet whose browser deleted its data.
- Check-out lock: a draft form open on one tablet shows *"In use on Tablet A by …"* (read-only, updated live) on the others. The lock is released on leaving the form and expires after 30 minutes if a tablet disappears. Finalized forms are locked in the database on every tablet; reopen (Admin approval) creates a new revision as before.
- Offline edits sync when the connection returns. The header shows ☁ Synced / Offline · N waiting / Sync problem. If a change can't be applied (form in use elsewhere or finalized there), the server version wins and this tablet's values go to the audit log.
- User accounts apply to all tablets. An Admin adds, edits, disables and resets users on any tablet (needs internet) through the `rg-admin` Edge Function. The app contains only the publishable key, never a secret key. Public sign-up is disabled. The first cloud Admin needs a one-time setup code.
- Admin screen: **Cloud sync** card with status, **Sync now**, the list of tablets (last seen, user, app revision) and **Disconnect this tablet**.
- Zip export, combined PDF, final PDF download and backup/restore work unchanged, including on a tablet that received the job from another tablet.

**For other shops**
- `js/config.js` holds all cloud settings. `supabase/migrations/001_init.sql` and `supabase/functions/rg-admin` work for any Supabase project. The new guide [docs/SETUP-FOR-OTHER-SHOPS.md](docs/SETUP-FOR-OTHER-SHOPS.md) covers forking, GitHub Pages, their own Supabase project, branding, the first Admin and Tablet IDs.

## Rev 1.1 – 2026-09-30 (build 2026-09-30.1)

**Fixed: "every time I open the app it asks me to create a new admin" (Firefox)**
- Cause: the app's login, user and database code was working. Accounts and jobs survived full browser restarts in Chrome, Edge (Chromium) and Firefox with normal settings. But when Firefox is set to **"Delete cookies and site data when Firefox is closed"** or **"Never remember history"** (or a private window is used), Firefox erases the app's IndexedDB data every time it closes. The app then found an empty device and silently showed first-run setup again.
- The setup screen now says *"Seeing this setup screen again?"*, explains that the browser deleted the data, and gives the exact steps for the browser in use. Firefox: Settings › Privacy & Security › Cookies and Site Data › turn off "Delete cookies and site data when Firefox is closed", or Manage Exceptions… › add `https://ram-gear.github.io` › **Allow**. Chrome/Edge have equivalent steps.
- The app asks the browser for persistent storage (`navigator.storage.persist()`) when the first admin is created, and from a **Keep data on this device** button. A home-screen warning appears while storage is not persistent, and the Admin screen shows the storage status with a **Request persistent storage** button.
- Setup now only runs on a device that has never had accounts. It never runs when user accounts, a legacy admin PIN, or Rev 1.0+ jobs exist. If jobs exist but the accounts are gone, the login screen offers **Restore accounts from a backup** instead.
- A storage read error (IndexedDB can't be opened, e.g. blocked by a privacy mode or another tab) now shows "Can't open this app's storage" with a **Try again** button, never the setup screen. Database upgrades close the old connection in other tabs (`onversionchange`) so they cannot get stuck.
- A newly downloaded version takes over automatically on the login screen (service worker `controllerchange`).

**Firefox / Chrome / Edge**
- The whole e2e suite runs in Playwright Chromium and Playwright Firefox with persistent profiles. It covers the main flow, login/admin, camera (fake media), PDF export, zip, backup/restore, the backup reminder, restarts, upgrades and clear-on-close.
- Browsers that can't share files (desktop Firefox) show **Download** instead of **Share** ("Download final PDF"). Sharing still falls back to a download elsewhere.
- Login screen: the cursor no longer jumps to the other field while the user is typing. In Firefox this could put the PIN into the username box.
- Screen changes run one at a time, so a quick tap while the Admin screen is loading can't mix two screens.

## Rev 1.0 – 2026-09-29 (build 2026-09-29.1)

First numbered release.

**Forms and jobs**
- Teardown Evaluation and Assembly Verification forms based on the bundled fillable PDF templates (the templates are unchanged). Autosave, required-item tracking, N/A marking and auto-fill of customer, work order, manufacturer, model and serial.
- Structure: Customers › Customer file › Job folder › Forms, with "Industrial Gearbox Data" as the home screen.
- Finalize produces a flattened final PDF with a Completion record and photo pages, and locks the form. Reopen (admin-approved) creates a new revision, and every revision is kept.
- Job folder export: a zip with all final PDFs, photos, `job-summary.txt` and a combined PDF, or the combined PDF alone.

**Photos**
- In-app full-screen camera (getUserMedia): rear camera preferred, ideal 1920×1080, switch camera, review/retake/use with caption, several shots in a row. It falls back to the device camera or file picker when the camera is unavailable or denied. Choose from gallery is still available.

**Users and security (local to each tablet)**
- Ram-Gear-branded login screen with the ram-gear.com logo, legal name and address, over the shop photo.
- Admin-managed user accounts (Admin / Technician) with no self sign-up. Passwords and PINs are stored only as salted PBKDF2-SHA-256 hashes.
- 5 failed sign-ins → 30 s lockout. Idle auto-lock after 15 min (adjustable). Log out button in the header.
- Admin approval for deletes, reopen, restore, Tablet ID change and password change. The audit log records user, approver and tablet.
- The earlier admin-PIN setup migrates to the first Admin user (same name and PIN).

**Traceability**
- Tablet ID per device: stamped "Created on" for jobs and "Inspected on" for forms, editable per draft form.
- Signed-in user stamped as "Created by", "Finalized by" and a prefilled "Inspected by".
- The revision (Rev + build) is shown on the login screen, in the header (About) and on the Admin screen, and stamped on Completion records, `job-summary.txt` and backups.

**Data safety**
- Backup / restore of all data (JSON), including users (hashes only), audit log, Tablet ID and backup settings.
- Backup reminder banner when data changed and the last backup is older than 1, 3 or 7 days (default 3), or there has never been one. Remind me later snoozes it for 24 h. Restoring never moves "last backup" back to an older date.
- Works fully offline after the first visit (service worker cache).

**Look**
- Colors taken from ram-gear.com: charcoal #2C2C2E header, teal #2E7386 primary buttons, #4396AC accent, #3E555C steel, #F3F5F6 light panels, #E8EAED page background. RG icons are in the new primary color.
