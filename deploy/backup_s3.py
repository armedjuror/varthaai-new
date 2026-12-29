#!/usr/bin/env python3
"""Keep the database backups in a private S3 bucket. Used by backup_db.sh.

  backup_s3.py setup              create the bucket (or check it) and lock it down
  backup_s3.py upload FILE        upload one backup, verify it, then delete old ones
  backup_s3.py fetch-latest FILE  download the newest backup to FILE

Needs a Python with boto3. Settings come from the environment:
  BACKUP_S3_BUCKET    a bucket used only for these backups
  BACKUP_S3_REGION    default ap-south-1
  BACKUP_S3_ENV_FILE  .env file holding AWS_ACCESS_KEY_ID and AWS_ACCESS_KEY_SECRET
                      (or AWS_SECRET_ACCESS_KEY). Read each time, never copied.
"""
import base64
import datetime as dt
import hashlib
import os
import sys

import boto3
from botocore.exceptions import ClientError
from dotenv import dotenv_values

PREFIX = 'varthaai-db/'
KEEP_DAYS = int(os.environ.get('KEEP_DAYS') or 10)
BUCKET = os.environ['BACKUP_S3_BUCKET']
REGION = os.environ.get('BACKUP_S3_REGION') or 'ap-south-1'


def client():
    creds = dotenv_values(os.environ['BACKUP_S3_ENV_FILE'])
    key = (creds.get('AWS_ACCESS_KEY_ID') or '').strip()
    secret = (creds.get('AWS_ACCESS_KEY_SECRET') or creds.get('AWS_SECRET_ACCESS_KEY') or '').strip()
    if not key or not secret:
        sys.exit('S3: no AWS key pair in BACKUP_S3_ENV_FILE')
    return boto3.client('s3', region_name=REGION, aws_access_key_id=key, aws_secret_access_key=secret)


def setup(s3):
    try:
        s3.head_bucket(Bucket=BUCKET)
        # These settings apply to the whole bucket, so never touch a shared one.
        objs = s3.list_objects_v2(Bucket=BUCKET, MaxKeys=1000).get('Contents', [])
        if any(not o['Key'].startswith(PREFIX) for o in objs):
            sys.exit(f'S3: {BUCKET} holds other files. Use a bucket only for backups.')
        print(f'{BUCKET} already exists')
    except ClientError as exc:
        if exc.response['Error']['Code'] not in ('404', 'NoSuchBucket'):
            raise
        extra = {} if REGION == 'us-east-1' else {
            'CreateBucketConfiguration': {'LocationConstraint': REGION}}
        s3.create_bucket(Bucket=BUCKET, **extra)
        print(f'created {BUCKET} in {REGION}')
    s3.put_public_access_block(Bucket=BUCKET, PublicAccessBlockConfiguration={
        'BlockPublicAcls': True, 'IgnorePublicAcls': True,
        'BlockPublicPolicy': True, 'RestrictPublicBuckets': True})
    s3.put_bucket_encryption(Bucket=BUCKET, ServerSideEncryptionConfiguration={
        'Rules': [{'ApplyServerSideEncryptionByDefault': {'SSEAlgorithm': 'AES256'}}]})
    print('private and encrypted')


def backups(s3):
    pages = s3.get_paginator('list_objects_v2').paginate(Bucket=BUCKET, Prefix=PREFIX)
    return [o for page in pages for o in page.get('Contents', [])]


def prune(s3):
    # Done here rather than by an S3 expiry rule: if the daily job ever stops,
    # a rule would go on deleting until no backup is left.
    # Half a day of slack, so a run's exact second doesn't change the count.
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=KEEP_DAYS - 0.5)
    for obj in backups(s3):
        if obj['LastModified'] < cutoff:
            s3.delete_object(Bucket=BUCKET, Key=obj['Key'])
            print(f"deleted old s3 backup {obj['Key']}")


def upload(s3, path):
    with open(path, 'rb') as fh:
        digest = base64.b64encode(hashlib.file_digest(fh, 'sha256').digest()).decode()
        fh.seek(0)
        key = PREFIX + os.path.basename(path)
        # S3 rejects the upload if what it received doesn't match this checksum.
        s3.put_object(Bucket=BUCKET, Key=key, Body=fh, ChecksumSHA256=digest)
    size = s3.head_object(Bucket=BUCKET, Key=key)['ContentLength']
    if size != os.path.getsize(path):
        sys.exit(f'S3: {key} has the wrong size')
    print(f's3 ok: s3://{BUCKET}/{key} ({size} bytes)')
    prune(s3)


def fetch_latest(s3, path):
    objs = backups(s3)
    if not objs:
        sys.exit('S3: no backups found')
    newest = max(objs, key=lambda o: o['LastModified'])
    s3.download_file(BUCKET, newest['Key'], path)
    print(f"downloaded {newest['Key']} from {newest['LastModified']:%Y-%m-%d %H:%M} UTC")


if __name__ == '__main__':
    args = sys.argv[1:]
    if args == ['setup']:
        setup(client())
    elif len(args) == 2 and args[0] == 'upload':
        upload(client(), args[1])
    elif len(args) == 2 and args[0] == 'fetch-latest':
        fetch_latest(client(), args[1])
    else:
        sys.exit(__doc__)
