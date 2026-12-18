# Copyright 2026 DFT Games Studios. All Rights Reserved.
"""Tests for generate_mcp_reference.py, and parity with Generate-MCPReference.ps1.

Run from the "UE5.8 and UEFN" folder:
    python -m unittest discover -s tests

The parity tests run both generators on tests/fixtures/dump, once under each
PowerShell on the PATH (Windows PowerShell 5.1 and PowerShell 7); they are
skipped when neither is found.
"""

import filecmp
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT_DIR = os.path.dirname(HERE)
FIXTURE_DUMP = os.path.join(HERE, "fixtures", "dump")
sys.path.insert(0, SCRIPT_DIR)

import generate_mcp_reference as gen  # noqa: E402

GUID = "64a53649-2d88-4c4f-99a9-d2ba84fc582e"


def make_project(root, uefn):
    os.makedirs(root, exist_ok=True)
    if uefn:
        open(os.path.join(root, "Game.uefnproject"), "w").close()
        open(os.path.join(root, GUID + ".uplugin"), "w").close()
    return root


class OneLineTests(unittest.TestCase):
    def test_joins_a_hard_wrapped_first_paragraph(self):
        text = "Searches the project for assets.\nOnly considers saved ones."
        self.assertEqual(gen.one_line(text),
                         "Searches the project for assets. Only considers saved ones")

    def test_marks_a_dropped_later_paragraph(self):
        self.assertEqual(gen.one_line("First paragraph.\n\nSecond one."),
                         "First paragraph...")

    def test_marks_a_cut_first_paragraph(self):
        text = "word " * 40
        out = gen.one_line(text, 30)
        self.assertTrue(out.endswith("..."))
        self.assertLessEqual(len(out), 33)

    def test_short_single_line_is_unchanged(self):
        self.assertEqual(gen.one_line("Saves one asset."), "Saves one asset")


class IndexGroupTests(unittest.TestCase):
    def test_groups(self):
        cases = {
            "editor_toolset.toolsets.asset.AssetTools": "Editor, assets and levels",
            "EditorToolset.ActorToolset": "Editor, assets and levels",
            "ConsoleToolset.LogsToolset": "Editor, assets and levels",
            "VerseToolset.VerseToolset": "Verse and Scene Graph",
            "VerseFieldsToolset.VerseFieldsToolset": "Verse and Scene Graph",
            "ValkyrieToolset.EntityToolset": "Verse and Scene Graph",
            "ValkyrieFortniteToolset.DeviceToolset": "Fortnite devices, sessions and quests",
            "QuestEditorAssistant.QuestEditorToolset": "Fortnite devices, sessions and quests",
            "UMGToolSet.UMGToolSet": "UI and widgets",
            "MVVMToolset.MVVMToolset": "UI and widgets",
            "animation_toolset.toolsets.sequencer.SequencerTools": "Animation and Sequencer",
            "NiagaraToolsets.NiagaraToolset_System": "Niagara FX",
            "InsightsToolset.TimingProfilerToolset": "Profiling",
            "SpatialProfilerToolset.ProfilerToolset": "Profiling",
            "GASToolsets.GameplayCueToolset": "Gameplay Ability System",
            "PCGToolset.PCGToolset": "PCG",
            "state_tree_toolset.toolsets.state_tree.StateTreeTools": "AI and logic",
            "ToolsetRegistry.AgentSkillToolset": "Other",
        }
        for name, group in cases.items():
            self.assertEqual(gen.index_group(name), group, name)
            self.assertIn(group, gen.GROUP_ORDER)


class StructTests(unittest.TestCase):
    def test_struct_parameter_is_named_and_registered(self):
        enums, structs = {}, {}
        schema = {"title": "AssetSearchFilter", "type": "object",
                  "properties": {"name": {"type": "string"}}}
        self.assertEqual(gen.type_name(schema, enums, structs), "AssetSearchFilter")
        self.assertIn("AssetSearchFilter", structs)

    def test_array_of_structs_shows_the_struct_name(self):
        enums, structs = {}, {}
        schema = {"type": "array", "items": {"title": "AssetTagFilter", "type": "object",
                                             "properties": {"key": {"type": "string"}}}}
        self.assertEqual(gen.type_name(schema, enums, structs), "[AssetTagFilter]")
        self.assertIn("AssetTagFilter", structs)

    def test_refs_are_not_structs(self):
        enums, structs = {}, {}
        schema = {"title": "Class@/Script/CoreUObject.Object", "type": "object",
                  "properties": {"refPath": {"type": "string"}}}
        self.assertEqual(gen.type_name(schema, enums, structs), "ref<Object>")
        self.assertEqual(structs, {})

    def test_structs_sort_alphabetically_ignoring_case(self):
        enums, structs = {}, {}
        for title in ("MetaSoundDefault", "MVVMViewConfig", "Actor"):
            gen.type_name({"title": title, "type": "object", "properties": {}},
                          enums, structs)
        names = [b.split("\n", 1)[0] for b in gen.struct_blocks(structs, enums)]
        self.assertEqual(names, ["## Actor", "## MetaSoundDefault", "## MVVMViewConfig"])

    def test_self_referencing_structs_terminate(self):
        enums, structs = {}, {}
        node = {"title": "Node", "type": "object", "properties": {}}
        node["properties"]["next"] = node
        node["properties"]["child"] = {"title": "Child", "type": "object",
                                       "properties": {"parent": node}}
        gen.type_name(node, enums, structs)
        names = [b.split("\n", 1)[0] for b in gen.struct_blocks(structs, enums)]
        self.assertEqual(names, ["## Child", "## Node"])

    def test_struct_lines_include_nested_structs_and_enums(self):
        enums, structs = {}, {}
        gen.type_name({"title": "AgentSkillDetails", "type": "object", "properties": {
            "instructions": {"type": "string", "description": "How to use it.", "default": ""},
            "colour": {"title": "LinearColor", "type": "object",
                       "properties": {"r": {"type": "number"}}, "required": ["r"]},
            "mode": {"title": "EMode", "type": "string", "enum": ["A", "B"]},
        }}, enums, structs)
        text = "\n".join(gen.struct_blocks(structs, enums))
        self.assertIn("## AgentSkillDetails", text)
        self.assertIn("- `instructions?: string = \"\"`\n  How to use it", text)
        self.assertIn("- `colour?: LinearColor`", text)
        self.assertIn("## LinearColor", text)
        self.assertIn("- `r: float`", text)
        self.assertIn("EMode", enums)


class ModeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def test_detects_a_uefn_project(self):
        p = make_project(os.path.join(self.tmp, "u"), uefn=True)
        self.assertEqual(gen.detect_mode(p), "uefn")
        self.assertEqual(gen.uefn_content_root(p), "/%s/" % GUID)

    def test_detects_an_unreal_project(self):
        p = make_project(os.path.join(self.tmp, "e"), uefn=False)
        self.assertEqual(gen.detect_mode(p), "unreal")
        self.assertIsNone(gen.uefn_content_root(p))

    def test_uefn_rules_use_the_content_root_and_uefn_names(self):
        text = gen.rules_text("uefn", "mcp_reference", "/%s/" % GUID, False)
        self.assertIn("/%s/" % GUID, text)
        self.assertNotIn("/Game/Materials", text)
        self.assertNotIn("ObjectTools.set_properties", text)
        self.assertIn("EditorToolset.ObjectToolset", text)
        self.assertIn("STRUCTS.md", text)
        self.assertIn("ListSkills", text)
        self.assertIn("GetSkills", text)
        self.assertIn("Ask the user before using it", text)
        self.assertIn("ValidateAssets", text)
        self.assertIn("`filter.assetType`", text)

    def test_python_approval_changes_the_wording(self):
        text = gen.rules_text("uefn", "mcp_reference", "/%s/" % GUID, True)
        self.assertIn("It is approved for this", text)
        self.assertNotIn("Ask the user before using it", text)

    def test_uefn_rules_without_a_plugin_use_a_placeholder(self):
        text = gen.rules_text("uefn", "mcp_reference", None, False)
        self.assertIn("/<project plugin name>/", text)

    def test_unreal_rules_mention_structs_and_skills(self):
        text = gen.rules_text("unreal", "mcp_reference", None, False)
        self.assertIn("STRUCTS.md", text)
        self.assertIn("ListSkills", text)
        self.assertIn("/Game/Materials", text)


class GenerateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def test_writes_structs_and_marks_cut_descriptions(self):
        project = make_project(os.path.join(self.tmp, "p"), uefn=True)
        rc = gen.main(["--project", project, "--from-dump", FIXTURE_DUMP, "--quiet"])
        self.assertEqual(rc, 0)
        ref = os.path.join(project, "mcp_reference")
        with open(os.path.join(ref, "STRUCTS.md"), encoding="utf-8") as fh:
            structs = fh.read()
        for name in ("AssetSearchFilter", "AssetTagFilter", "AgentSkillDetails",
                     "LinearColor", "CodeBlock"):
            self.assertIn("## %s" % name, structs)
        with open(os.path.join(ref, "toolsets", "EditorToolset.AssetToolset.md"),
                  encoding="utf-8") as fh:
            ts = fh.read()
        self.assertIn("filter?: AssetSearchFilter", ts)
        self.assertIn("First paragraph of a tool description...", ts)
        with open(os.path.join(project, "CLAUDE.md"), encoding="utf-8") as fh:
            rules = fh.read()
        self.assertIn("/%s/" % GUID, rules)
        with open(os.path.join(ref, "INDEX.md"), encoding="utf-8") as fh:
            index = fh.read()
        self.assertIn("## Verse and Scene Graph", index)
        self.assertIn("## Fortnite devices, sessions and quests", index)

    def test_mode_overrides_detection(self):
        project = make_project(os.path.join(self.tmp, "p"), uefn=True)
        gen.main(["--project", project, "--from-dump", FIXTURE_DUMP, "--quiet",
                  "--mode", "UNREAL"])
        with open(os.path.join(project, "CLAUDE.md"), encoding="utf-8") as fh:
            self.assertNotIn("This is a UEFN project", fh.read())

    def test_structs_split_and_stale_parts_go(self):
        # A bracket in the path must not stop the clean-up of old parts
        project = make_project(os.path.join(self.tmp, "p [v2]"), uefn=True)
        ref = os.path.join(project, "mcp_reference")
        gen.main(["--project", project, "--from-dump", FIXTURE_DUMP, "--quiet",
                  "--budget", "300"])
        parts = sorted(f for f in os.listdir(ref) if f.startswith("STRUCTS.part"))
        self.assertGreater(len(parts), 1)
        with open(os.path.join(ref, "STRUCTS.md"), encoding="utf-8") as fh:
            listing = fh.read()
        for p in parts:
            self.assertIn("`%s`:" % p, listing)
        gen.main(["--project", project, "--from-dump", FIXTURE_DUMP, "--quiet"])
        self.assertEqual([f for f in os.listdir(ref) if f.startswith("STRUCTS.part")], [])
        self.assertEqual([f for f in os.listdir(ref) if f.startswith("INDEX.part")], [])


def find_powershells():
    """Every PowerShell on the PATH: Windows PowerShell 5.1 and PowerShell 7."""
    return [p for p in (shutil.which(exe) for exe in ("powershell", "pwsh")) if p]


@unittest.skipIf(not find_powershells(), "PowerShell not found")
class ParityTests(unittest.TestCase):
    """Both generators must write byte-identical files, on every PowerShell found."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def run_both(self, uefn, extra_py, extra_ps):
        py = make_project(os.path.join(self.tmp, "py [x]"), uefn)
        rc = gen.main(["--project", py, "--from-dump", FIXTURE_DUMP, "--quiet"] + extra_py)
        self.assertEqual(rc, 0)
        outputs = []
        for i, shell in enumerate(find_powershells()):
            ps = make_project(os.path.join(self.tmp, "ps%d [x]" % i), uefn)
            subprocess.run(
                [shell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                 os.path.join(SCRIPT_DIR, "Generate-MCPReference.ps1"),
                 "-Project", ps, "-FromDump", FIXTURE_DUMP, "-Quiet"] + extra_ps,
                check=True, stdout=subprocess.DEVNULL)
            outputs.append(ps)
        return py, outputs

    def assert_same_tree(self, a, b):
        cmp = filecmp.dircmp(a, b)
        self.assertEqual(cmp.left_only, [], "only in Python output")
        self.assertEqual(cmp.right_only, [], "only in PowerShell output")
        for name in cmp.common_files:
            with open(os.path.join(a, name), "rb") as fa, open(os.path.join(b, name), "rb") as fb:
                self.assertEqual(fa.read(), fb.read(), name)
        for sub in cmp.common_dirs:
            self.assert_same_tree(os.path.join(a, sub), os.path.join(b, sub))

    def check(self, uefn, extra_py, extra_ps):
        py, outputs = self.run_both(uefn, extra_py, extra_ps)
        for ps in outputs:
            self.assert_same_tree(py, ps)

    def test_uefn_project(self):
        self.check(True, [], [])

    def test_uefn_project_python_approved(self):
        self.check(True, ["--python-approved"], ["-PythonApproved"])

    def test_unreal_project(self):
        self.check(False, [], [])

    def test_split_structs(self):
        self.check(True, ["--budget", "300"], ["-Budget", "300"])


if __name__ == "__main__":
    unittest.main()
