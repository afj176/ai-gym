"""Autopilot: Agent lab tools that find and add a dataset from Hugging Face. Each runs only after the user approves
its step, and does what the Datasets screens do with the same code. Approving a dataset for export stays with the user.

Mirrors windows/src/AiGym/AutopilotTools.cs: hub.import downloads the split's Parquet files and reads them as one
table, exactly as the Add dataset screen does.
"""
from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

from . import datasets, hub, sources, web


class SetupRequired(Exception):
    """Ends the step as SetupRequired with this message (LabSetupException)."""


@dataclass(frozen=True)
class Search:
    query: str
    results: list


@dataclass(frozen=True)
class Review:
    dataset: hub.HubDataset
    review: hub.HubReview
    preview: hub.HubPreview | None


@dataclass(frozen=True)
class Imported:
    dataset: datasets.Dataset
    mapping: sources.SourceMapping
    report: sources.CheckReport


SEARCH_RESULTS = 8
PREVIEW_ROWS = 3
ADDED = "added by Autopilot"


def _clip(text: str, length: int) -> str:
    return text if len(text) <= length else text[:length] + "…"


def _plural(count: int, word: str) -> str:
    return word if count == 1 else word + "s"


def search(client: hub.HubClient, query: str) -> tuple[str, dict, Search]:
    """The most downloaded matches, without gated ones, which Autopilot cannot open."""
    query = sources.trim(query)
    if not 2 <= len(query) <= 200:
        raise ValueError("Search for 2–200 characters.")
    found = [d for d in client.search(query) if not d.gated][:SEARCH_RESULTS]
    data = [{"dataset": d.id, "license": d.license or "none stated", "nonCommercial": d.non_commercial, "rows": d.size,
             "downloads": d.downloads, "tasks": d.tasks} for d in found]
    summary = (f"No open datasets found for \"{query}\"." if not found else
               f"{len(found)} open datasets for \"{query}\", most downloaded first: {', '.join(d.id for d in found[:3])}.")
    return summary, {"query": query, "results": data}, Search(query, found)


def review(client: hub.HubClient, dataset_id: str) -> tuple[str, dict, Review]:
    """Licence, splits and the first rows with column types, so a plan can choose a split. Nothing is downloaded."""
    found = client.review(hub.repo(sources.trim(dataset_id)))
    if found.gated:
        raise SetupRequired(f"{found.id} is gated. Accept its terms on Hugging Face and add a read token, or add it yourself from Datasets.")
    split = found.splits[0]
    preview = None
    try:
        preview = client.first_rows(found.id, split.config, split.split)
    except OSError:
        pass
    license = found.license or "none stated"
    data = {
        "dataset": found.id,
        "commit": found.revision,
        "license": license,
        "splits": [{"config": s.config, "split": s.split, "rows": s.rows, "bytes": s.parquet_bytes} for s in found.splits],
        "columns": [] if preview is None else [{"name": c, "type": preview.types[i]} for i, c in enumerate(preview.columns)],
        "sampleRows": [] if preview is None else [
            {c: _clip(sources.text(cells[i]) if i < len(cells) else "", 200) for i, c in enumerate(preview.columns)}
            for cells in preview.rows[:PREVIEW_ROWS]],
    }
    summary = (f"{found.id}: {len(found.splits)} {_plural(len(found.splits), 'split')}, first is {split.split} with {split.rows:,} rows; licence {license}"
               + ("." if preview is None else f"; columns {', '.join(preview.columns[:8])}."))
    dataset = hub.HubDataset(found.id, found.license, (), 0, 0, "", found.gated)
    return summary, data, Review(dataset, found, preview)


def _sample(preview: hub.HubPreview, dataset_id: str) -> sources.SourceTable:
    rows = [{c: (cells[i] if i < len(cells) else sources.MISSING) for i, c in enumerate(preview.columns)} for cells in preview.rows]
    return sources.table_from_rows(dataset_id, "Parquet", "Parquet", "", 0, rows, label=dataset_id)


def import_split(client: hub.HubClient, root: str | Path, dataset_id: str, split: str, keep: int,
                 progress: Callable[[str, int | None, int | None], None] | None = None, cancel: web.Cancel = None) -> tuple[str, dict, Imported]:
    """Downloads one split, maps it with what detection suggests, checks it, keeps up to `keep` conversations and saves
    a new dataset. Refuses when the columns are not recognised, so nothing is saved on a guess."""
    if not 2 <= keep <= datasets.MAX_EXAMPLES:
        raise ValueError(f"Keep between 2 and {datasets.MAX_EXAMPLES:,} conversations.")
    found = client.review(hub.repo(sources.trim(dataset_id)))
    if found.gated:
        raise SetupRequired(f"{found.id} is gated. Add it yourself from Datasets after accepting its terms.")
    wanted = sources.trim(split).lower()
    chosen = next((s for s in found.splits if s.split.lower() == wanted or f"{s.config}/{s.split}".lower() == wanted), None)
    if chosen is None:
        raise ValueError(f"{found.id} has no split called {split}. It has: {', '.join(s.split for s in found.splits)}.")
    # Check the columns on the free preview first, so a dataset that cannot be mapped is refused before a large download.
    try:
        preview = client.first_rows(found.id, chosen.config, chosen.split)
        sample = _sample(preview, found.id) if preview.rows else None
        if sample is not None and not sources.detect(sample, sources.profile(sample))[2]:
            raise SetupRequired(f"The columns of {found.id} were not recognised ({', '.join(preview.columns[:8])}), so nothing was downloaded. "
                                "Add it from Datasets and map the columns yourself.")
    except OSError:
        pass

    def downloaded(done: int, total: int) -> None:
        if progress:
            progress("Downloading", done >> 10, total >> 10)
    download = client.download(found, chosen, root, downloaded, cancel)
    if progress:
        progress("Reading and mapping the rows", None, None)
    table = sources.read_parts(download.paths, hub.label(found, chosen), hub.origin(found, chosen) + " · " + ADDED, cancel)
    columns = sources.profile(table)
    mapping, why, sure = sources.detect(table, columns)
    if not sure:
        raise SetupRequired(f"The columns of {found.id} were not recognised ({', '.join(table.columns[:8])}). "
                            "Add it from Datasets and map the columns yourself.")
    conversion = sources.convert(table, mapping, cancel)
    web.stop_if(cancel)
    options = sources.CheckOptions(keep)
    report = sources.check(conversion.examples, options, cancel=cancel)
    reason = sources.blocker(report)
    if reason is not None:
        raise SetupRequired(reason)
    web.stop_if(cancel)
    dataset = sources.save(root, found.id.split("/")[-1], [(table, mapping, conversion)], options, report)
    data: dict[str, Any] = {
        "datasetId": dataset.id, "name": dataset.name, "source": table.origin, "shape": mapping.shape, "entityColumn": mapping.entity_column,
        "why": why, "rows": len(table.rows), "conversations": len(conversion.examples), "removed": conversion.removed,
        "duplicates": report.duplicates, "leaks": report.leaks, "saved": len(report.examples), "entities": report.entities,
        "heldOutEntities": report.held_out_entities, "training": report.training, "heldOut": report.held_out,
        "emails": report.emails, "phones": report.phones,
    }
    shape = next(title for key, title, _ in sources.SHAPES if key == mapping.shape)
    summary = (f"Saved {len(report.examples):,} conversations as {dataset.name} ({shape}, entity {mapping.entity_column or 'per row'}). "
               "It is not approved for export: review it in Datasets first.")
    return summary, data, Imported(dataset, mapping, report)
