"""Export unread Gmail counts for users in a Google Workspace customer."""

import argparse
import csv
import json
import sys
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from google.auth.exceptions import GoogleAuthError
from google.oauth2 import service_account
from googleapiclient.discovery import build
from googleapiclient.errors import HttpError
from httplib2 import HttpLib2Error


DIRECTORY_SCOPE = "https://www.googleapis.com/auth/admin.directory.user.readonly"
GMAIL_SCOPE = "https://www.googleapis.com/auth/gmail.metadata"
API_ERRORS = (GoogleAuthError, HttpError, HttpLib2Error, OSError)
DIRECTORY_ERRORS = (*API_ERRORS, ValueError)
HEADERS = ("Имя пользователя", "Email", "Непрочитанные во входящих", "Дата проверки")


def markdown_row(values):
    cells = []
    for value in values:
        cell = "" if value is None else str(value)
        cell = cell.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        cell = cell.replace(chr(92), "&#92;").replace("|", "&#124;")
        cells.append(cell.replace(chr(13) + chr(10), "<br>").replace(chr(10), "<br>").replace(chr(13), "<br>"))
    return "| " + " | ".join(cells) + " |"


def write_report(path, rows):
    if path.suffix.lower() == ".csv":
        with path.open("w", newline="", encoding="utf-8-sig") as output:
            writer = csv.writer(output, delimiter=";")
            writer.writerow(HEADERS)
            writer.writerows((csv_text(name), csv_text(email), inbox, checked_at)
                             for name, email, inbox, checked_at in rows)
        return

    lines = [
        "# Отчёт по непрочитанным письмам El Pixel",
        "",
        "Время проверки указано по Минску (Europe/Minsk).",
        "",
        markdown_row(HEADERS),
        markdown_row(("---", "---", "---:", "---")),
        *(markdown_row(row) for row in rows),
    ]
    path.write_text(chr(10).join(lines) + chr(10), encoding="utf-8")


def pages(method, **options):
    while True:
        response = method(**options).execute(num_retries=3)
        yield response
        token = response.get("nextPageToken")
        if not token:
            return
        options["pageToken"] = token


def inbox_unread_count(credentials, email):
    delegated = credentials.with_scopes([GMAIL_SCOPE]).with_subject(email)
    with build("gmail", "v1", credentials=delegated) as gmail:
        mailbox = gmail.users()
        inbox = mailbox.labels().get(
            userId="me", id="INBOX", fields="messagesUnread"
        ).execute(num_retries=3)
    return inbox.get("messagesUnread", 0)


def csv_text(value):
    if value.lstrip().startswith(("=", "+", "-", "@")) or value.startswith(("\t", "\r", "\n")):
        return "'" + value
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--credentials", required=True, help="Service account JSON file")
    parser.add_argument("--admin", required=True, help="Workspace administrator email")
    parser.add_argument("--output", type=Path, default=Path(__file__).with_name("workspace_unread.md"))
    parser.add_argument(
        "--accounts", type=Path, default=Path(__file__).with_name("workspace_accounts.txt"),
        help="Text file with one Workspace email per line",
    )
    parser.add_argument("--chat-users", nargs="+", help="Resolve email addresses to Google Chat user IDs")
    args = parser.parse_args()
    if args.chat_users:
        try:
            credentials = service_account.Credentials.from_service_account_file(args.credentials)
            delegated = credentials.with_scopes([DIRECTORY_SCOPE]).with_subject(args.admin)
            with build("admin", "directory_v1", credentials=delegated) as directory:
                ids = [
                    directory.users().get(userKey=email, fields="id").execute(num_retries=3)["id"]
                    for email in args.chat_users
                ]
            print(json.dumps(ids))
        except (*DIRECTORY_ERRORS, KeyError) as error:
            parser.exit(1, f"Directory: {error_status(error)}\n")
        return 0
    if args.output.suffix.lower() not in {".md", ".csv"}:
        parser.error("--output must end in .md or .csv.")
    try:
        minsk = ZoneInfo("Europe/Minsk")
    except ZoneInfoNotFoundError:
        parser.error("Europe/Minsk timezone data is missing. Install tzdata with python -m pip install tzdata.")

    try:
        selected_accounts = {
            line.strip().casefold()
            for line in args.accounts.read_text(encoding="utf-8-sig").splitlines()
            if line.strip()
        }
    except (OSError, UnicodeError):
        parser.exit(1, f"Could not read account list: {ascii(str(args.accounts))}\n")
    if not selected_accounts:
        parser.exit(1, "The account list is empty.\n")

    try:
        credentials = service_account.Credentials.from_service_account_file(args.credentials)
        delegated = credentials.with_scopes([DIRECTORY_SCOPE]).with_subject(args.admin)
        with build("admin", "directory_v1", credentials=delegated) as directory:
            users = [
                user
                for page in pages(
                    directory.users().list, customer="my_customer", maxResults=500,
                    fields="nextPageToken,users(name/fullName,primaryEmail,isMailboxSetup)",
                )
                for user in page.get("users", [])
            ]
    except DIRECTORY_ERRORS as error:
        parser.exit(1, f"Directory: {error_status(error)}\n")

    users = [user for user in users if user["primaryEmail"].casefold() in selected_accounts]
    missing_accounts = selected_accounts - {user["primaryEmail"].casefold() for user in users}
    if missing_accounts:
        missing = ", ".join(sorted(missing_accounts))
        parser.exit(1, f"Accounts missing from Directory: {ascii(missing)}\n")

    rows = []
    failures = 0
    for user in users:
        email = user["primaryEmail"]
        name = user.get("name", {}).get("fullName") or email
        inbox = None
        if user.get("isMailboxSetup") is False:
            failures += 1
            print(f"{ascii(email)}: Gmail mailbox is not set up.", file=sys.stderr)
        else:
            try:
                inbox = inbox_unread_count(credentials, email)
            except API_ERRORS as error:
                failures += 1
                print(f"{ascii(email)}: {error_status(error)}", file=sys.stderr)

        checked_at = datetime.now(minsk).isoformat(sep=" ", timespec="seconds")
        rows.append((name, email, inbox, checked_at))

    rows.sort(key=lambda row: (row[2] is None, -(row[2] or 0), row[1].casefold()))
    write_report(args.output, rows)
    print(f"Users: {len(rows)}. Mailbox errors: {failures}. Report: {ascii(str(args.output))}")
    return 2 if failures else 0


def error_status(error):
    if isinstance(error, HttpError):
        return f"HTTP {error.resp.status}"
    return type(error).__name__


if __name__ == "__main__":
    sys.exit(main())
