"""The model that suggests an account: a small text encoder with one output per account.

Shared by training, scoring and serving, so all three read a transaction the same way.
"""
import json
import pathlib
import re

import torch
import torch.nn.functional as F
from safetensors.torch import load_file, save_file
from transformers import AutoModel, AutoTokenizer

BASE = "BAAI/bge-base-en-v1.5"  # MIT licence, 109 million parameters
REVISION = "a5beb1e3e68b9ab74eb54cfd186867f64f240e1a"
SCALE = 20  # turns similarities, which stay between -1 and 1, into useful probabilities


def text(state):
    """What the model reads: no amount, and no store or order numbers."""
    description, category = state["description"], state.get("bank_category") or ""
    kept = " ".join(re.sub(r"\S*\d\S*", " ", description).split()) or description
    return (f"{kept} | {category}" if category else kept).lower()


class Classifier(torch.nn.Module):
    def __init__(self, encoder, tokenizer, accounts, head=None, bias=None):
        super().__init__()
        self.encoder, self.tokenizer, self.accounts = encoder, tokenizer, accounts
        if head is None:  # start from the accounts' own names, so rare ones are not blank
            encoder.eval()
            with torch.no_grad():
                head = self.embed([a.removeprefix("Expenses:").replace(":", " ").lower() for a in accounts])
            bias = torch.zeros(len(accounts), device=head.device)
        self.head, self.bias = torch.nn.Parameter(head.clone()), torch.nn.Parameter(bias.clone())

    @classmethod
    def untrained(cls, accounts, device):
        encoder = AutoModel.from_pretrained(BASE, revision=REVISION, dtype=torch.float32).to(device)
        return cls(encoder, AutoTokenizer.from_pretrained(BASE, revision=REVISION), accounts)

    @classmethod
    def load(cls, folder, device="cpu"):
        folder = pathlib.Path(folder)
        encoder = AutoModel.from_pretrained(folder, dtype=torch.float32, local_files_only=True)
        tokenizer = AutoTokenizer.from_pretrained(folder, local_files_only=True)
        accounts = json.loads((folder / "accounts.json").read_text())
        return cls(encoder, tokenizer, accounts, **load_file(folder / "head.safetensors")).to(device).eval()

    def save(self, folder):
        folder = pathlib.Path(folder)
        folder.mkdir(parents=True, exist_ok=True)
        self.encoder.save_pretrained(folder)
        self.tokenizer.save_pretrained(folder)
        save_file({"head": self.head.detach().cpu(), "bias": self.bias.detach().cpu()}, folder / "head.safetensors")
        (folder / "accounts.json").write_text(json.dumps(self.accounts))

    def embed(self, texts):
        tokens = self.tokenizer(texts, padding=True, truncation=True, max_length=48, return_tensors="pt")
        tokens = tokens.to(self.encoder.device)
        hidden, mask = self.encoder(**tokens).last_hidden_state, tokens["attention_mask"][..., None]
        return F.normalize((hidden * mask).sum(1) / mask.sum(1), dim=-1)

    def forward(self, texts):
        return SCALE * self.embed(texts) @ F.normalize(self.head, dim=-1).T + self.bias

    @torch.inference_mode()
    def predict(self, states):
        """[(account, probability)] in the order given."""
        answers = []
        for start in range(0, len(states), 32):
            best = self([text(s) for s in states[start:start + 32]]).softmax(-1).max(-1)
            answers += [(self.accounts[i], p) for i, p in zip(best.indices.tolist(), best.values.tolist())]
        return answers
