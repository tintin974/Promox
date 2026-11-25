#!/usr/bin/env python3
"""Synchronise le registre CSV des accès OpenVPN avec la PKI et l’envoi SMTP."""

import argparse
import csv
import fcntl
import io
import json
import os
import re
import socket
import stat
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from email import policy
from email.headerregistry import Address
from email.message import EmailMessage
from email.utils import format_datetime
from pathlib import Path
from uuid import uuid4
from zoneinfo import ZoneInfo


CONFIG = Path('/etc/openvpn-profils')
STATE = Path('/var/lib/openvpn-profils')
SERVER = Path('/etc/openvpn/server')
EASYRSA = SERVER / 'easy-rsa'
PKI = EASYRSA / 'pki'
INSTALLER = Path('/usr/local/sbin/openvpn-install-ca30.sh')
MANAGEMENT = '/run/openvpn-server/server.sock'
UNIT = 'openvpn-server@server.service'
SENDER = 'admin.runpsi@orange.fr'
FILE_TIMEZONE = 'Asia/Dubai'
MIGRATION = timedelta(days=30)
USER = re.compile(r'[a-z][a-z0-9_-]{0,23}\Z')
CN_SUFFIX = re.compile(r'[0-9a-f]{16}\Z')


def now():
    return datetime.now(timezone.utc)


def campaign_year(instant):
    local_date = instant.astimezone(ZoneInfo(FILE_TIMEZONE)).date()
    return local_date.year if local_date.month == 12 else local_date.year - 1


def validity_days(instant):
    issued = instant.astimezone(ZoneInfo(FILE_TIMEZONE)).date()
    day = 28 if (issued.month, issued.day) == (2, 29) else issued.day
    anniversary = issued.replace(year=issued.year + 1, day=day)
    return (anniversary + MIGRATION - issued).days


def run(*args, data=None, cwd=None, timeout=90, extra_env=None):
    result = subprocess.run(
        args, input=data if data is not None else b'', capture_output=True,
        cwd=cwd, timeout=timeout, env={**os.environ, 'LC_ALL': 'C', **(extra_env or {})},
    )
    if result.returncode:
        errors = result.stderr.decode(errors='replace').strip()
        if not errors and args[0] == str(INSTALLER):
            errors = result.stdout.decode(errors='replace').strip()
        detail = f' : {errors[-600:]}' if errors else ''
        raise ValueError(f'{Path(args[0]).name}, code {result.returncode}{detail}')
    return result.stdout


def read_users(path, private=False):
    data = read_private(path) if private else path.read_bytes()
    with io.StringIO(data.decode('utf-8-sig'), newline='') as stream:
        rows = csv.reader(stream, delimiter=';', strict=True)
        if next(rows, None) != ['nom', 'email']:
            raise ValueError('En-tête du CSV attendu : nom;email.')
        users = {}
        for row in rows:
            if not row:
                continue
            if len(row) != 2:
                raise ValueError(f'Ligne {rows.line_num} : deux colonnes attendues.')
            user, email = (field.strip() for field in row)
            if not USER.fullmatch(user) or user in users:
                raise ValueError(f'Ligne {rows.line_num} : nom invalide ou en double.')
            recipient = Address(addr_spec=email)
            if not email.isascii() or not recipient.domain or recipient.addr_spec != email:
                raise ValueError(f'Ligne {rows.line_num} : adresse e-mail invalide.')
            users[user] = email
        return users


def read_private(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o077:
        raise ValueError(f'{path} doit appartenir à root et être accessible à root seul.')
    return path.read_bytes()


def atomic_write(path, data, mode=0o600):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=f'.{path.name}.', delete=False) as stream:
        temporary = Path(stream.name)
        try:
            os.fchmod(stream.fileno(), mode)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
            temporary.replace(path)
            directory_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
        finally:
            temporary.unlink(missing_ok=True)


def read_state(path):
    state = json.loads(read_private(path))
    if not isinstance(state, dict) or state.keys() != {'users'} or not isinstance(state['users'], dict):
        raise ValueError('Registre local invalide.')
    for user, record in state['users'].items():
        if (not USER.fullmatch(user) or set(record) != {'retiring', 'profiles'}
                or type(record['retiring']) is not bool or not isinstance(record['profiles'], list)):
            raise ValueError('Registre local invalide.')
        prefix = f'gestion-{user}-'
        identifiers = set()
        pending = 0
        for profile in record['profiles']:
            cn = profile['cn']
            if (set(profile) != {'cn', 'status', 'campaign', 'days', 'retire_at'} or not cn.startswith(prefix)
                    or not CN_SUFFIX.fullmatch(cn[len(prefix):]) or cn in identifiers
                    or profile['status'] not in {'pending', 'sent'}
                    or type(profile['campaign']) is not int or profile['days'] not in {395, 396}):
                raise ValueError('Certificat invalide ou en double dans le registre.')
            if profile['retire_at'] is not None:
                deadline = datetime.fromisoformat(profile['retire_at'])
                if deadline.utcoffset() != timedelta(0) or profile['status'] != 'sent':
                    raise ValueError('Date de fin de migration invalide dans le registre.')
            identifiers.add(cn)
            pending += profile['status'] == 'pending'
        if pending > 1:
            raise ValueError('Plusieurs envois en attente pour un même utilisateur.')
    return state


@dataclass(frozen=True)
class Certificate:
    status: str
    expires: datetime
    serial: int

    def is_valid(self):
        return self.status == 'V' and self.expires > now()


def index_expiry(value):
    if re.fullmatch(r'[0-9]{12}Z', value):
        value = ('20' if int(value[:2]) < 50 else '19') + value
    return datetime.strptime(value, '%Y%m%d%H%M%SZ').replace(tzinfo=timezone.utc)


def read_index():
    certificates = {}
    for line in (PKI / 'index.txt').read_text(encoding='ascii').splitlines():
        status, expiry, _, serial, _, subject = line.split('\t', 5)
        match = re.fullmatch(r'/CN=(gestion-[a-z][a-z0-9_-]{0,23}-[0-9a-f]{16})', subject)
        if match:
            cn = match[1]
            if cn in certificates or status not in {'V', 'R', 'E'}:
                raise ValueError('Entrée inattendue dans l’index de la PKI.')
            certificates[cn] = Certificate(status, index_expiry(expiry), int(serial, 16))
    return certificates


def verify_profile(draft, cn, expires, days):
    profile = read_private(draft)
    match = re.search(rb'(?ms)^<cert>\s*(.*?)^</cert>', profile)
    if not match or not re.search(rb'(?m)^remote\s+\S+', profile) or b'<key>' not in profile:
        raise ValueError('Le fichier OpenVPN généré est incomplet.')
    issued = PKI / 'issued' / f'{cn}.crt'
    embedded = run('openssl', 'x509', '-outform', 'DER', data=match[1])
    if embedded != run('openssl', 'x509', '-in', str(issued), '-outform', 'DER'):
        raise ValueError('Le certificat du fichier OpenVPN diffère du certificat émis.')
    dates = run('openssl', 'x509', '-in', str(issued), '-noout', '-dates').decode('ascii')
    values = dict(line.split('=', 1) for line in dates.splitlines())
    start, end = (datetime.strptime(values[key], '%b %d %H:%M:%S %Y GMT').replace(tzinfo=timezone.utc)
                  for key in ('notBefore', 'notAfter'))
    if end - start != timedelta(days=days) or end != expires or not start <= now() < end:
        raise ValueError(f'La durée du certificat émis ne correspond pas aux {days} jours attendus.')
    run('openssl', 'verify', '-purpose', 'sslclient', '-CAfile', str(PKI / 'ca.crt'), str(issued))
    return profile, start


def crl_serials(path):
    data = run('openssl', 'crl', '-in', str(path), '-noout', '-text',
               '-verify', '-CAfile', str(PKI / 'ca.crt'))
    return {int(serial, 16) for serial in re.findall(rb'Serial Number: ([0-9A-Fa-f]+)', data)}


def disconnect(cn):
    state = subprocess.run(['systemctl', 'show', '--property=ActiveState', '--value', UNIT],
                           capture_output=True, text=True, check=True, timeout=10).stdout.strip()
    if state in {'inactive', 'failed'}:
        return
    with socket.socket(socket.AF_UNIX) as channel:
        channel.settimeout(5)
        channel.connect(MANAGEMENT)
        channel.sendall(f'kill {cn}\n'.encode('ascii'))
        with channel.makefile('rb') as response:
            for line in response:
                if line.startswith(b'SUCCESS:') or (line.startswith(b'ERROR:') and b'not found' in line.lower()):
                    return
                if line.startswith(b'ERROR:'):
                    break
    raise ValueError(f'OpenVPN n’a pas confirmé la déconnexion pour {cn}.')


def revoke(cn, certificate):
    if certificate.is_valid():
        run(str(EASYRSA / 'easyrsa'), '--batch', 'revoke-issued', cn, cwd=EASYRSA)
        certificate = read_index()[cn]
        if certificate.status != 'R':
            raise ValueError(f'La PKI n’a pas confirmé la révocation pour {cn}.')
    if certificate.status == 'R' and certificate.expires > now():
        crl = SERVER / 'crl.pem'
        if not crl.is_file() or certificate.serial not in crl_serials(crl):
            run(str(EASYRSA / 'easyrsa'), '--batch', 'gen-crl', cwd=EASYRSA,
                extra_env={'EASYRSA_CRL_DAYS': '5475'})
            fresh_crl = PKI / 'crl.pem'
            if certificate.serial not in crl_serials(fresh_crl):
                raise ValueError(f'Le certificat {cn} manque dans la nouvelle CRL.')
            atomic_write(crl, fresh_crl.read_bytes(), mode=0o644)
    disconnect(cn)
    print(f'Accès clôturé : {cn}', flush=True)


def send_profile(user, email, cn, expires, start, profile):
    local_start = start.astimezone(ZoneInfo(FILE_TIMEZONE))
    attachment = f'{user}{local_start:%Y%m%d}.ovpn'
    message = EmailMessage(policy=policy.SMTP)
    message['From'] = SENDER
    message['To'] = email
    message['Subject'] = f'Profil OpenVPN – {user}'
    message['Date'] = format_datetime(start, usegmt=True)
    message['Message-ID'] = f'<{cn}@orange.fr>'
    message.set_content(
        f'Enregistre et importe le fichier joint dans OpenVPN Connect.\n'
        f'Expiration du certificat : {expires:%Y-%m-%d %H:%M:%S} UTC.\n'
    )
    message.add_attachment(profile, maintype='application', subtype='octet-stream', filename=attachment)
    run('msmtp', f'--file={CONFIG / "msmtprc"}', '--account=vpn', '--', email,
        data=message.as_bytes())
    print(f'Profil {attachment} accepté par le relais SMTP pour {user}.', flush=True)


class Synchronizer:
    def __init__(self, users, directory, csv_path):
        self.users = users
        self.csv_path = csv_path
        self.spool = directory / 'profils'
        self.path = directory / 'registre.json'
        self.state = read_state(self.path)

    def save(self):
        atomic_write(self.path, json.dumps(self.state, indent=2).encode('utf-8') + b'\n')

    def close_profile(self, record, profile):
        cn = profile['cn']
        certificate = read_index().get(cn)
        if certificate is not None:
            revoke(cn, certificate)
        (self.spool / f'{cn}.ovpn').unlink(missing_ok=True)
        record['profiles'].remove(profile)
        self.save()

    def retirement(self, user, record):
        if not record['retiring']:
            record['retiring'] = True
            self.save()
        for profile in record['profiles']:
            (self.spool / f'{profile["cn"]}.ovpn').unlink(missing_ok=True)
        certificates = read_index()
        errors = []
        for profile in record['profiles']:
            cn = profile['cn']
            if cn in certificates:
                try:
                    revoke(cn, certificates[cn])
                except (OSError, ValueError, subprocess.SubprocessError) as error:
                    errors.append(str(error))
        if errors:
            raise ValueError(' | '.join(errors))
        del self.state['users'][user]
        self.save()

    def provision(self, user):
        record = self.state['users'].setdefault(user, {'retiring': False, 'profiles': []})
        if record['retiring']:
            return
        instant = now()
        year = campaign_year(instant)
        for profile in list(record['profiles']):
            retire_at = profile['retire_at']
            if ((retire_at is not None and datetime.fromisoformat(retire_at) <= instant)
                    or (profile['status'] == 'pending' and profile['campaign'] < year)):
                self.close_profile(record, profile)
        certificates = read_index()
        pending = next((item for item in record['profiles'] if item['status'] == 'pending'), None)
        if pending is None:
            if any(item['campaign'] == year and item['cn'] in certificates
                   and certificates[item['cn']].is_valid()
                   for item in record['profiles']):
                return
            pending = {'cn': f'gestion-{user}-{uuid4().hex[:16]}', 'status': 'pending',
                       'campaign': year, 'days': validity_days(instant), 'retire_at': None}
            record['profiles'].append(pending)
            self.save()

        cn = pending['cn']
        draft = self.spool / f'{cn}.ovpn'
        certificate = certificates.get(cn)
        try:
            if certificate is None:
                draft.unlink(missing_ok=True)
                run(str(INSTALLER), '--no-log', 'client', 'add', cn, '--cert-days', str(pending['days']),
                    '--output', str(draft), cwd=self.spool)
                certificate = read_index()[cn]
            if not certificate.is_valid():
                raise ValueError(f'Certificat en attente invalide : {cn}.')
            profile, start = verify_profile(draft, cn, certificate.expires, pending['days'])
        except (OSError, KeyError, ValueError, subprocess.SubprocessError):
            self.close_profile(record, pending)
            raise

        # Le même profil et le même Message-ID sont réutilisés après un refus SMTP.
        if read_users(self.csv_path, private=True).get(user) != self.users[user]:
            raise ValueError('Utilisateur ou adresse modifiés pendant le traitement. Nouvel examen au prochain passage.')
        send_profile(user, self.users[user], cn, certificate.expires, start, profile)
        deadline = (now() + MIGRATION).isoformat()
        for older in record['profiles']:
            if older['status'] == 'sent' and older['retire_at'] is None:
                older['retire_at'] = deadline
        pending['status'] = 'sent'
        self.save()
        draft.unlink(missing_ok=True)

    def sync(self):
        errors = []
        for user, record in list(self.state['users'].items()):
            if user not in self.users or record['retiring']:
                try:
                    self.retirement(user, record)
                except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
                    errors.append(f'{user} : révocation en attente : {error}')
        for user in self.users:
            try:
                self.provision(user)
            except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
                errors.append(f'{user} : création ou envoi en attente : {error}')
        for error in errors:
            print(error, file=sys.stderr)
        return int(bool(errors))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verifier-csv', type=Path, help='Contrôle la liste sans agir sur le VPN.')
    args = parser.parse_args()
    if args.verifier_csv:
        print(f'CSV valide : {len(read_users(args.verifier_csv))} utilisateur(s).')
        return 0
    if os.geteuid() != 0:
        raise ValueError('La synchronisation doit être exécutée par root.')
    os.umask(0o077)
    with (STATE / 'synchronisation.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        csv_path = CONFIG / 'utilisateurs-vpn.csv'
        users = read_users(csv_path, private=True)
        return Synchronizer(users, STATE, csv_path).sync()


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, TypeError, csv.Error, subprocess.SubprocessError) as error:
        sys.exit(f'Synchronisation interrompue : {error}')
