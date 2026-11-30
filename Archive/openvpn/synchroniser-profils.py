#!/usr/bin/env python3
"""Synchronise le registre CSV des accès OpenVPN avec la PKI et l’envoi SMTP."""

import argparse
from contextlib import contextmanager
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
FILE_TIMEZONE = 'Indian/Reunion'
CONNECTION_HISTORY = Path('/var/lib/openvpn-profils-connexions')
USER = re.compile(r'[a-z][a-z0-9_-]{0,23}\Z')
PREFIX = re.compile(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}\Z')
CN_SUFFIX = re.compile(r'[0-9a-f]{16}\Z')
MANAGED_CN = re.compile(r'gestion-([a-z][a-z0-9_-]{0,23})-[0-9a-f]{16}\Z')


def now():
    return datetime.now(timezone.utc)


def campaign_interval_hours(days):
    transition = min(30 * 24, (days * 30 * 24 + 364) // 365)
    return days * 24 - transition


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
            if not valid_email(email):
                raise ValueError(f'Ligne {rows.line_num} : adresse e-mail invalide.')
            users[user] = email
        return users


def valid_email(email):
    try:
        recipient = Address(addr_spec=email)
        return email.isascii() and bool(recipient.domain) and recipient.addr_spec == email
    except ValueError:
        return False


def certificate_days():
    days = int(read_private(CONFIG / 'duree-certificats').decode('ascii').strip())
    if not 1 <= days <= 3650:
        raise ValueError('Durée des certificats attendue : de 1 à 3650 jours.')
    return days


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
    if (not isinstance(state, dict) or set(state) - {'campaign_hour'} != {'users'}
            or not isinstance(state['users'], dict)
            or ('campaign_hour' in state and (type(state['campaign_hour']) is not int or state['campaign_hour'] < 0))):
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
            if (set(profile) - {'campaign', 'days'} != {'cn', 'status'} or not cn.startswith(prefix)
                    or not CN_SUFFIX.fullmatch(cn[len(prefix):]) or cn in identifiers
                    or profile['status'] not in {'pending', 'sent'}
                    or ('campaign' in profile and type(profile['campaign']) is not int)
                    or ('days' in profile and (type(profile['days']) is not int or not 1 <= profile['days'] <= 3650))):
                raise ValueError('Certificat invalide ou en double dans le registre.')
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
    prefix = read_private(CONFIG / 'prefixe-profils').decode('ascii').strip()
    if not PREFIX.fullmatch(prefix):
        raise ValueError('Préfixe de fichiers .ovpn invalide.')
    attachment = f'{prefix}-{user.capitalize()}{local_start:%Y%m}.ovpn'
    message = EmailMessage(policy=policy.SMTP)
    smtp = read_private(CONFIG / 'msmtprc').decode('utf-8')
    sender = next((line.split(None, 1)[1].strip() for line in smtp.splitlines()
                   if line.split()[:1] == ['from'] and len(line.split()) > 1), '')
    if not valid_email(sender):
        raise ValueError('Adresse expéditrice introuvable dans la configuration SMTP.')
    message['From'] = sender
    message['To'] = email
    message['Subject'] = f'Profil OpenVPN – {user}'
    message['Date'] = format_datetime(start, usegmt=True)
    message['Message-ID'] = f'<{cn}@{Address(addr_spec=sender).domain}>'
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
        self.days = certificate_days()

    def save(self):
        atomic_write(self.path, json.dumps(self.state, indent=2).encode('utf-8') + b'\n')

    def current_campaign(self):
        hour = int(now().timestamp()) // 3600
        previous = self.state.get('campaign_hour')
        interval = campaign_interval_hours(self.days)
        if previous is None or hour >= previous + interval:
            self.state['campaign_hour'] = hour
            self.save()
            print(f'Campagne commune lancée. Intervalle : {interval} h.', flush=True)
        return self.state['campaign_hour']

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

    def provision(self, user, current_campaign):
        record = self.state['users'].setdefault(user, {'retiring': False, 'profiles': []})
        if record['retiring']:
            return
        certificates = read_index()
        for profile in list(record['profiles']):
            certificate = certificates.get(profile['cn'])
            if certificate is not None and not certificate.is_valid():
                self.close_profile(record, profile)
        pending = next((item for item in record['profiles'] if item['status'] == 'pending'), None)
        if pending is not None and pending.get('campaign') != current_campaign:
            self.close_profile(record, pending)
            pending = None
        if pending is None:
            if any(item.get('campaign') == current_campaign and item['cn'] in certificates
                   and certificates[item['cn']].is_valid()
                   for item in record['profiles']):
                return
            pending = {'cn': f'gestion-{user}-{uuid4().hex[:16]}', 'status': 'pending',
                       'campaign': current_campaign, 'days': self.days}
            record['profiles'].append(pending)
            self.save()

        cn = pending['cn']
        days = pending.get('days', 2) if certificates.get(cn) else self.days
        draft = self.spool / f'{cn}.ovpn'
        certificate = certificates.get(cn)
        try:
            if certificate is None:
                if pending.get('days') != days:
                    pending['days'] = days
                    self.save()
                draft.unlink(missing_ok=True)
                run(str(INSTALLER), '--no-log', 'client', 'add', cn, '--cert-days', str(days),
                    '--output', str(draft), cwd=self.spool)
                certificate = read_index()[cn]
            if not certificate.is_valid():
                raise ValueError(f'Certificat en attente invalide : {cn}.')
            profile, start = verify_profile(draft, cn, certificate.expires, days)
        except (OSError, KeyError, ValueError, subprocess.SubprocessError):
            self.close_profile(record, pending)
            raise

        # Le même profil et le même Message-ID sont réutilisés après un refus SMTP.
        if read_users(self.csv_path, private=True).get(user) != self.users[user]:
            raise ValueError('Utilisateur ou adresse modifiés pendant le traitement. Nouvel examen au prochain passage.')
        send_profile(user, self.users[user], cn, certificate.expires, start, profile)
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
        if self.users:
            current_campaign = self.current_campaign()
            for user in self.users:
                try:
                    self.provision(user, current_campaign)
                except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
                    errors.append(f'{user} : création ou envoi en attente : {error}')
        for error in errors:
            print(error, file=sys.stderr)
        return int(bool(errors))


def connected_clients():
    connections = {}
    fields = None
    with socket.socket(socket.AF_UNIX) as channel:
        channel.settimeout(5)
        channel.connect(MANAGEMENT)
        channel.sendall(b'status 3\n')
        with channel.makefile('r', encoding='utf-8', errors='replace') as response:
            for line in response:
                row = line.rstrip('\r\n').split('\t')
                if row[:2] == ['HEADER', 'CLIENT_LIST']:
                    fields = row[2:]
                elif row[0] == 'CLIENT_LIST' and fields is not None:
                    record = dict(zip(fields, row[1:]))
                    match = MANAGED_CN.fullmatch(record.get('Common Name', ''))
                    if match:
                        joined = int(record['Connected Since (time_t)'])
                        user = match[1]
                        connections[user] = max(joined, connections.get(user, 0))
                elif row[0] == 'END':
                    return connections
                elif row[0].startswith('ERROR:'):
                    break
    raise ValueError('Réponse incomplète du socket OpenVPN.')


def last_connection(user):
    try:
        fd = os.open(CONNECTION_HISTORY / user, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            if stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                timestamp = int(stream.read(24))
                if 0 < timestamp <= int(now().timestamp()):
                    return timestamp
    except (OSError, ValueError):
        pass
    return 0


def local_time(instant):
    return instant.astimezone(ZoneInfo(FILE_TIMEZONE)).strftime('%Y-%m-%d %H:%M:%S')


def show_clients(users):
    state = read_state(STATE / 'registre.json')['users']
    certificates = read_index()
    try:
        connected = connected_clients()
    except (OSError, ValueError, KeyError) as error:
        print(f'État des connexions indisponible : {error}')
        connected = None
    print('Nom | État | Dernière connexion (La Réunion) | Expiration du dernier certificat')
    for user in sorted(users.keys() | state.keys()):
        if connected is None:
            online, current = 'inconnu', 0
        else:
            current = connected.get(user, 0)
            online = 'connecté' if current else 'déconnecté'
        if user not in users:
            online += ' / retrait en attente'
        last = max(last_connection(user), current)
        seen = local_time(datetime.fromtimestamp(last, timezone.utc)) if last else 'aucune enregistrée'
        dates = [certificates[item['cn']].expires for item in state.get(user, {}).get('profiles', [])
                 if item['cn'] in certificates and certificates[item['cn']].is_valid()]
        expires = local_time(max(dates)) if dates else 'aucun valide'
        print(f'{user} | {online} | {seen} | {expires}')


@contextmanager
def locked():
    with (STATE / 'synchronisation.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def save_users(path, users):
    stream = io.StringIO(newline='')
    rows = csv.writer(stream, delimiter=';', lineterminator='\n')
    rows.writerow(('nom', 'email'))
    rows.writerows(users.items())
    atomic_write(path, stream.getvalue().encode('utf-8'))


def manage_clients(path):
    actions = '\n1. Lister les clients\n2. Ajouter au CSV\n3. Retirer du CSV\n4. Synchroniser maintenant\n0. Quitter\n'
    while True:
        print(actions)
        try:
            choice = input('Choix : ').strip()
            if choice == '0':
                return 0
            if choice in {'2', '3'}:
                user = input('Nom du client : ').strip()
                if not USER.fullmatch(user):
                    raise ValueError('Nom invalide. Utiliser des minuscules, chiffres, _ ou -.')
                if choice == '2':
                    email = input('Adresse e-mail : ').strip()
                    if not valid_email(email):
                        raise ValueError('Adresse e-mail invalide.')
                elif input(f'Retirer {user} et révoquer ses certificats ? [o/N] ').strip().lower() != 'o':
                    continue
            elif choice not in {'1', '4'}:
                raise ValueError('Choix inconnu.')
            with locked():
                users = read_users(path, private=True)
                if choice == '1':
                    show_clients(users)
                elif choice == '4':
                    if Synchronizer(users, STATE, path).sync():
                        print('Le traitement a signalé des erreurs. Les opérations en attente seront retentées.')
                else:
                    if choice == '2':
                        if user in users:
                            raise ValueError('Ce nom existe déjà dans le CSV.')
                        users[user] = email
                    else:
                        if user not in users:
                            raise ValueError('Ce nom ne figure pas dans le CSV.')
                        del users[user]
                    save_users(path, users)
                    print('CSV mis à jour. Traitement à la prochaine heure pleine ou via le choix 4.')
        except EOFError:
            return 0
        except (OSError, ValueError, KeyError, csv.Error) as error:
            print(f'Erreur : {error}', file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verifier-csv', type=Path, help='Contrôle la liste sans agir sur le VPN.')
    parser.add_argument('--manage', action='store_true', help='Ouvre le menu de gestion des clients.')
    args = parser.parse_args()
    if args.verifier_csv:
        print(f'CSV valide : {len(read_users(args.verifier_csv))} utilisateur(s).')
        return 0
    if os.geteuid() != 0:
        raise ValueError('La synchronisation doit être exécutée par root.')
    os.umask(0o077)
    csv_path = CONFIG / 'utilisateurs-vpn.csv'
    if args.manage:
        return manage_clients(csv_path)
    with locked():
        users = read_users(csv_path, private=True)
        return Synchronizer(users, STATE, csv_path).sync()


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, TypeError, csv.Error, subprocess.SubprocessError) as error:
        sys.exit(f'Synchronisation interrompue : {error}')
