"""Bouwt ewowo_supabase_setup.sql uit Nuvio's self-host-migraties + ewowo_watch_party.sql.

Gebruik (in deze map):  python build_setup.py
"""
import glob
import os

HEADER = '''-- ============================================================================
-- ewowo: complete database-setup voor een (gratis) Supabase Cloud-project
--
-- Uitvoeren: Supabase-dashboard > SQL Editor > New query > dit hele bestand
-- plakken > Run. Eén keer uitvoeren op een nieuw, leeg project.
--
-- Inhoud:
--   1. Nuvio's database-schema uit github.com/NuvioMedia/self-host
--      (Apache-2.0, zie nuvio-self-host/LICENSE en NOTICE), met één aanpassing:
--      regels "ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin" staan uit,
--      want daar heeft een Supabase Cloud-project geen rechten voor.
--   2. ewowo_watch_party.sql: de serverkant van samen kijken.
--
-- Gegenereerd door supabase/build_setup.py; pas de losse bestanden aan, niet dit.
-- ============================================================================
'''

ALTER_SKIP = """ALTER FUNCTION public.sync_restore_account_backup(jsonb, text)
    SET nuvio.skip_profile_defaults = 'on';"""


def restore_function_with_skip(baseline: str) -> str:
    """Supabase Cloud verbiedt 'ALTER FUNCTION ... SET nuvio.*' (42501).
    Zelfde effect: de herstelfunctie zet de instelling zelf, alleen voor die transactie."""
    start = baseline.index("CREATE FUNCTION public.sync_restore_account_backup(")
    end = baseline.index("\n$_$;", start) + len("\n$_$;")
    body = baseline[start:end].replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION", 1)
    marker = "\nBEGIN\n"
    i = body.index(marker) + len(marker)
    return (body[:i]
            + "    -- ewowo: vervangt 'ALTER FUNCTION ... SET nuvio.skip_profile_defaults' (mag niet op Supabase Cloud)\n"
            + "    PERFORM set_config('nuvio.skip_profile_defaults', 'on', true);\n"
            + body[i:])


def migration(path: str, baseline: str) -> str:
    text = open(path, encoding="utf-8").read()
    if ALTER_SKIP in text:
        text = text.replace(ALTER_SKIP, restore_function_with_skip(baseline))
    lines = []
    for line in text.splitlines():
        if line.lstrip().upper().startswith("ALTER DEFAULT PRIVILEGES FOR ROLE SUPABASE_ADMIN"):
            line = "-- [ewowo: uit op Supabase Cloud] " + line
        lines.append(line)
    return f"\n-- >>>>>>>>>>>>>>>> {os.path.basename(path)}\n" + "\n".join(lines) + "\n"


def write(name: str, header: str, first_migration: int) -> None:
    paths = sorted(glob.glob("nuvio-self-host/*.sql"))
    baseline = open(paths[0], encoding="utf-8").read()
    parts = [header]
    for path in paths:
        if int(os.path.basename(path)[:14]) >= first_migration:
            parts.append(migration(path, baseline))
    for extra in ("ewowo_watch_party.sql", "ewowo_watch_party_chat.sql"):
        parts.append(f"\n-- >>>>>>>>>>>>>>>> {extra}\n" + open(extra, encoding="utf-8").read())
    with open(name, "w", encoding="utf-8", newline="\n") as out:
        out.write("".join(parts))
    print(name, "geschreven")


write("ewowo_supabase_setup.sql", HEADER, 0)
# Voor een project waar onderdelen 0 t/m 6 al staan (eerste poging stopte bij 7).
write("ewowo_supabase_vervolg.sql",
      "-- ewowo: vervolg van de setup, vanaf Nuvio-onderdeel 7 (0 t/m 6 staan er al).\n"
      "-- Gegenereerd door supabase/build_setup.py.\n", 7)
