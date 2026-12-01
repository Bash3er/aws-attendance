import csv
import io
import json
import logging
import os
from contextlib import closing
from datetime import datetime, timezone
from pathlib import PurePosixPath
from urllib.parse import unquote_plus

import boto3
from botocore.exceptions import ClientError

logger = logging.getLogger()
logger.setLevel(logging.INFO)
s3 = boto3.client("s3")
REQUIRED_FIELDS = {"student_id", "name", "classes_held", "classes_attended"}


def summarize(contents):
    reader = csv.DictReader(io.StringIO(contents, newline=""), strict=True)
    headers = reader.fieldnames or []
    missing = REQUIRED_FIELDS.difference(headers)
    if missing:
        raise ValueError("missing columns: " + ", ".join(sorted(missing)))
    if len(headers) != len(set(headers)):
        raise ValueError("duplicate column names")

    percentages = []
    below = []
    for row in reader:
        if None in row or any(value is None for value in row.values()):
            raise ValueError(f"wrong number of fields on line {reader.line_num}")
        student_id, name = row["student_id"].strip(), row["name"].strip()
        try:
            held = int(row["classes_held"])
            attended = int(row["classes_attended"])
        except ValueError as error:
            raise ValueError(f"invalid integer on line {reader.line_num}") from error
        if not student_id or not name or not 0 <= attended <= held or held == 0:
            raise ValueError(f"invalid attendance row on line {reader.line_num}")
        percentage = attended * 100 / held
        percentages.append(percentage)
        if attended * 4 < held * 3:
            below.append({
                "student_id": student_id,
                "name": name,
                "attendance_percentage": round(percentage, 2),
            })

    if not percentages:
        raise ValueError("no student rows")
    return {
        "student_count": len(percentages),
        "average_attendance_percentage": round(sum(percentages) / len(percentages), 2),
        "students_below_75": below,
    }


def lambda_handler(event, context):
    for record in event.get("Records", []):
        bucket = record["s3"]["bucket"]["name"]
        obj = record["s3"]["object"]
        key = unquote_plus(obj["key"])
        if not key.lower().endswith(".csv"):
            logger.warning("Skipping %s: expected a .csv file", key)
            continue

        response = s3.get_object(Bucket=bucket, Key=key, VersionId=obj["versionId"])
        try:
            with closing(response["Body"]) as body:
                summary = summarize(body.read().decode("utf-8-sig"))
        except (ValueError, csv.Error) as error:
            logger.warning("Skipping %s: %s", key, error)
            continue

        event_time = datetime.fromisoformat(record["eventTime"].replace("Z", "+00:00"))
        timestamp = event_time.astimezone(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
        # The sequencer distinguishes rapid uploads and is stable across event retries.
        path = PurePosixPath(key)
        output_key = str(path.with_name(f"{path.stem}-{timestamp}-{obj['sequencer']}.json"))
        try:
            s3.put_object(
                Bucket=os.environ["OUTPUT_BUCKET"],
                Key=output_key,
                Body=json.dumps(summary, ensure_ascii=False, indent=2).encode("utf-8"),
                ContentType="application/json",
                IfNoneMatch="*",
            )
        except ClientError as error:
            if error.response["Error"]["Code"] not in {"PreconditionFailed", "412"}:
                raise
            logger.info("Already processed %s -> %s", key, output_key)
            continue
        logger.info("Processed %s -> %s (%d students)", key, output_key, summary["student_count"])
