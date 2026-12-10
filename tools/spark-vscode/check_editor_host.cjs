const assert = require("node:assert/strict");
const fs = require("node:fs/promises");
const path = require("node:path");
const {setTimeout: delay} = require("node:timers/promises");
const vscode = require("vscode");

async function until(read, description) {
  const deadline = Date.now() + 40000;
  while (Date.now() < deadline) {
    const result = await read();
    if (result) return result;
    await delay(200);
  }
  throw new Error("Timed out waiting for " + description);
}

exports.run = async () => {
  const probe = JSON.parse(await fs.readFile(path.join(__dirname, "probe.json"), "utf8"));
  const outcome = {editor: vscode.env.appName, version: vscode.version};
  try {
    const extension = vscode.extensions.getExtension("ash-local.ash-spark");
    assert(extension, "Ash Spark must be installed in the test profile");
    assert(extension.extensionPath.startsWith(probe.extensions + path.sep));
    assert.equal(extension.packageJSON.version, probe.version);
    outcome.extensionPath = extension.extensionPath;
    assert(vscode.workspace.isTrusted);
    outcome.extension = extension.packageJSON.version;

    const open = name => vscode.workspace.openTextDocument(path.join(probe.workspace, name));
    const document = await open("build.spark");
    assert.equal(document.languageId, "ash-spark");
    const editor = await vscode.window.showTextDocument(document);
    const diagnostics = () => vscode.languages.getDiagnostics(document.uri).filter(item => item.source === "Ash Spark");
    const error = await until(() => diagnostics().find(item => item.severity === vscode.DiagnosticSeverity.Error &&
      item.message.includes("unknown option :limt")), "query option error");
    assert(extension.isActive);
    assert.equal(document.getText(error.range), "limt");
    outcome.errorToken = document.getText(error.range);

    const completion = await until(async () => {
      const items = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        document.uri, error.range.start);
      return items?.items.find(item => item.label === "limit" && item.range instanceof vscode.Range);
    }, "native query option completion");
    assert.equal(document.getText(completion.range), "limt");
    assert.equal(completion.insertText, "limit");
    outcome.completion = completion.label;

    assert(await editor.edit(edit => edit.replace(error.range, "limit")));
    assert(!diagnostics().some(item => item.message.includes("unknown option :limt")));
    const warning = await until(() => {
      const items = diagnostics();
      if (items.some(item => item.severity === vscode.DiagnosticSeverity.Error)) return null;
      return items.find(item => item.severity === vscode.DiagnosticSeverity.Warning &&
        item.message.includes("Primary read action"));
    }, "native warning after correcting the unsaved error");
    assert(document.isDirty);
    assert(warning.range.start.line >= 10 && warning.range.start.line <= 13);
    outcome.warning = warning.message.split("\n")[0];

    const deselectField = document.getText().indexOf("deselect: [:subtitle]") + "deselect: [".length;
    const deselectRange = new vscode.Range(document.positionAt(deselectField),
      document.positionAt(deselectField + ":subtitle".length));
    assert(await editor.edit(edit => edit.replace(deselectRange, ":subtitl")));
    const deselectWarning = await until(() => diagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message === "Unknown attribute :subtitl in deselect."
    ), "deselect field warning");
    assert.equal(document.getText(deselectWarning.range), ":subtitl");
    outcome.deselectWarningToken = document.getText(deselectWarning.range);
    assert(await editor.edit(edit => edit.replace(deselectWarning.range, ":subtitle")));
    await until(() => !diagnostics().some(item => item.message === deselectWarning.message),
      "deselect warning to clear after correcting the field");

    const queryFieldRanges = ["sort: [", "load: ["].map(option => {
      const offset = document.getText().indexOf(option + ":title");
      assert(offset >= 0);
      const start = offset + option.length;
      return new vscode.Range(document.positionAt(start), document.positionAt(start + ":title".length));
    });
    assert(await editor.edit(edit => {
      for (const range of queryFieldRanges) edit.replace(range, ":titel");
    }));
    const queryFieldErrors = await until(() => {
      const errors = diagnostics().filter(item =>
        item.severity === vscode.DiagnosticSeverity.Error && item.message.includes("titel"));
      return errors.length === 2 && errors;
    }, "separate ranges for the same typo in sort and load");
    for (const [index, message] of ["No such field titel", ":titel is not a valid load"].entries()) {
      const error = queryFieldErrors.find(item => item.message.includes(message));
      assert(error, "Expected a diagnostic containing " + message);
      assert(error.range.isEqual(queryFieldRanges[index]));
    }
    outcome.queryOptionErrorTokens = queryFieldErrors.map(item => document.getText(item.range));
    assert(await editor.edit(edit => {
      for (const range of queryFieldRanges) edit.replace(range, ":title");
    }));
    await until(() => !diagnostics().some(item => item.message.includes("titel")),
      "sort and load errors to clear after correcting both fields");

    const sortInputPrefix = 'sort_input: "title,-';
    const sortInputOffset = document.getText().indexOf(sortInputPrefix);
    assert(sortInputOffset >= 0);
    const sortInputStart = sortInputOffset + sortInputPrefix.length;
    const sortInputField = new vscode.Range(document.positionAt(sortInputStart),
      document.positionAt(sortInputStart + "subtitle".length));

    const sortInputCompletion = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        document.uri, document.positionAt(sortInputStart + "sub".length));
      return results?.items.find(item => item.label === "subtitle" && item.range instanceof vscode.Range);
    }, "field completion inside a quoted sort input");
    assert(sortInputCompletion.range.isEqual(sortInputField));
    assert.equal(sortInputCompletion.insertText, "subtitle");
    outcome.quotedSortCompletion = sortInputCompletion.label;

    assert(await editor.edit(edit => edit.replace(sortInputField, "subtitl")));
    const sortInputError = await until(() => diagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Error &&
      item.message.includes("No such field subtitl")
    ), "sort input diagnostic inside a string");
    assert.equal(document.getText(sortInputError.range), "subtitl");
    assert(sortInputError.range.start.isEqual(sortInputField.start));
    outcome.sortInputErrorToken = document.getText(sortInputError.range);
    assert(await editor.edit(edit => edit.replace(sortInputError.range, "subtitle")));
    await until(() => !diagnostics().some(item => item.message === sortInputError.message),
      "sort input error to clear after correcting the field");


    const concatField = document.positionAt(document.getText().indexOf("concat([:title, :subtitle") +
      "concat([:title, :sub".length);
    const concatCompletion = await until(async () => {
      const items = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        document.uri, concatField);
      return items?.items.find(item => item.label === ":subtitle" && item.range instanceof vscode.Range);
    }, "built-in calculation field completion in query preparation");
    assert.equal(document.getText(concatCompletion.range), ":subtitle");
    outcome.concatFieldCompletion = concatCompletion.label;

    assert(await editor.edit(edit => edit.replace(concatCompletion.range, ":subtitl")));
    const concatError = await until(() => diagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Error &&
      item.message === "Unknown field :subtitl in concat."
    ), "unknown concat field diagnostic");
    assert.equal(document.getText(concatError.range), ":subtitl");
    outcome.concatFieldErrorToken = document.getText(concatError.range);
    assert(await editor.edit(edit => edit.replace(concatError.range, ":subtitle")));
    await until(() => !diagnostics().some(item => item.message === concatError.message),
      "concat diagnostic to clear after correcting the field");

    const fieldList = "[:title, :subtitle]";
    const fieldListOffset = document.getText().indexOf("concat(" + fieldList) + "concat(".length;
    const fieldListRange = new vscode.Range(document.positionAt(fieldListOffset),
      document.positionAt(fieldListOffset + fieldList.length));
    assert(await editor.edit(edit => edit.replace(fieldListRange, ":title")));
    const scalarError = await until(() => diagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Error &&
      item.message === "Expected a list of field names in concat, got: :title."
    ), "concat field-list diagnostic");
    assert.equal(document.getText(scalarError.range), ":title");
    outcome.concatInvalidArgumentToken = document.getText(scalarError.range);
    assert(await editor.edit(edit => edit.replace(scalarError.range, fieldList)));
    await until(() => !diagnostics().some(item => item.message === scalarError.message),
      "concat diagnostic to clear after restoring the field list");

    const helper = document.positionAt(document.getText().indexOf("build(") + 1);
    const hover = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeHoverProvider", document.uri, helper);
      return results?.find(item => item.range && document.getText(item.range) === "build");
    }, "Spark helper hover");
    assert(hover.contents.some(content => content.value.includes("build(")));
    outcome.hover = document.getText(hover.range);

    const title = document.positionAt(document.getText().indexOf(":title") + 2);
    const titleHover = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeHoverProvider", document.uri, title);
      return results?.find(item => item.contents.some(content => content.value.includes("Title shown in the feed.")));
    }, "authored attribute description hover");
    assert.equal(document.getText(titleHover.range), ":title");
    outcome.descriptionHover = true;

    const primaryKey = document.getText().indexOf("uuid_primary_key :id");
    assert(primaryKey >= 0);
    const keyPosition = document.positionAt(primaryKey + "uuid_primary_key :i".length);
    const keyHover = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeHoverProvider", document.uri, keyPosition);
      return results?.find(item => item.contents.some(content => content.value.includes("primary key column")));
    }, "native UUID primary key hover");
    assert.equal(document.getText(keyHover.range), ":id");
    assert(keyHover.contents.some(content => content.value.includes("uuid_primary_key :id, :uuid")));
    outcome.schemaDeclarationHover = true;

    const trim = document.getText().indexOf("trim?: true");
    assert(trim >= 0);
    const trimPosition = document.positionAt(trim + 3);
    const trimOption = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        document.uri, trimPosition);
      return result?.items.find(item => item.label === "trim?" && item.range instanceof vscode.Range);
    }, "expression keyword completion");
    assert.equal(document.getText(trimOption.range), "trim?");
    assert.equal(trimOption.insertText, "trim?");
    const trimDoc = typeof trimOption.documentation === "string"
      ? trimOption.documentation : trimOption.documentation?.value;
    assert(trimDoc?.includes("trim empty strings"));

    const trimValue = document.positionAt(trim + "trim?: ".length);
    const booleanOptions = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        document.uri, trimValue);
      const values = result?.items.map(item => item.label) ?? [];
      return values.includes("true") && values.includes("false") && values;
    }, "boolean expression keyword values");
    assert(booleanOptions.includes("trim_blanks"));
    assert(!booleanOptions.includes("title"));
    outcome.expressionOption = {name: trimOption.label, values: booleanOptions};

    const typedValueRange = new vscode.Range(trimValue, trimValue.translate(0, "true".length));
    assert(await editor.edit(edit => edit.replace(typedValueRange, ":unknown")));
    const invalidOptionValue = await until(() => diagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
        item.message.includes("expression function `string_split` expects :boolean") &&
        document.getText(item.range) === ":unknown"
    ), "expression keyword value warning");
    assert.equal(document.getText(invalidOptionValue.range), ":unknown");

    const compoundValue = "[true, false]";
    assert(await editor.edit(edit => edit.replace(invalidOptionValue.range, compoundValue)));
    await until(() => diagnostics().find(item => item.message === invalidOptionValue.message &&
      document.getText(item.range) === compoundValue), "compound expression keyword warning");


    assert(await editor.edit(edit => edit.replace(trimOption.range, "trm?")));
    const unknownOption = await until(() => diagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning && item.message.startsWith("Unknown option `trm?`")
    ), "misspelled expression keyword warning");
    assert(document.isDirty);
    assert.equal(document.getText(unknownOption.range), "trm?");
    const unknownValue = document.positionAt(document.getText().indexOf("trm?: ") + "trm?: ".length);
    const unknownValueRange = new vscode.Range(unknownValue, unknownValue.translate(0, compoundValue.length));
    assert(await editor.edit(edit => {
      edit.replace(unknownOption.range, "trim?");
      edit.replace(unknownValueRange, "true");
    }));
    await until(() => !diagnostics().some(item => item.message === unknownOption.message ||
      item.message === invalidOptionValue.message), "expression keyword warnings to clear after correction");
    assert(await editor.edit(edit => edit.replace(typedValueRange, "title")));
    const incompatibleField = await until(() => diagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message === invalidOptionValue.message && document.getText(item.range) === "title"
    ), "expression keyword field type warning");
    assert(await editor.edit(edit => edit.replace(incompatibleField.range, "trim_blanks")));
    await until(() => !diagnostics().some(item => item.message === incompatibleField.message),
      "expression keyword field type warning to clear after using a boolean field");
    const booleanFieldRange = new vscode.Range(incompatibleField.range.start,
      incompatibleField.range.start.translate(0, "trim_blanks".length));
    const computedOption = "string_length(title)";
    assert(await editor.edit(edit => edit.replace(booleanFieldRange, computedOption)));
    const incompatibleHelper = await until(() => diagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message === invalidOptionValue.message && document.getText(item.range) === computedOption
    ), "expression keyword helper return type warning");
    assert(await editor.edit(edit => edit.replace(incompatibleHelper.range, "true")));
    await until(() => !diagnostics().some(item => item.message === incompatibleHelper.message),
      "expression keyword helper type warning to clear after correction");
    outcome.expressionOptionWarnings = ["trm?", ":unknown", compoundValue, "title", computedOption];

    const argumentCall = "arg(:keep)";
    const argumentStart = document.getText().indexOf(argumentCall);
    assert(argumentStart >= 0);
    const argumentCursor = document.positionAt(argumentStart + "arg(:".length);
    const argumentItems = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        document.uri, argumentCursor);
      return result?.items.some(item => item.label === "keep") && result.items;
    }, "typed calculation argument in an expression option");
    const keep = argumentItems.find(item => item.label === "keep");
    assert.equal(keep.insertText, ":keep");
    assert(!argumentItems.some(item => item.label === "contents"));
    outcome.typedExpressionArgument = keep.label;

    assert(await editor.edit(edit => edit.replace(typedValueRange, "ref(:trim_blanks)")));
    const referenceCursor = trimValue.translate(0, "ref(:".length);
    const referenceItems = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        document.uri, referenceCursor);
      return result?.items.some(item => item.label === ":trim_blanks") && result.items;
    }, "typed field reference in an expression option");
    const referenceField = referenceItems.find(item => item.label === ":trim_blanks");
    assert.equal(referenceField.insertText, ":trim_blanks");
    assert(!referenceItems.some(item => item.label === ":title"));
    outcome.typedExpressionReference = referenceField.label;

    const lookupCall = "arg(:trim_blanks)";
    const lookupStart = document.getText().indexOf(lookupCall);
    assert(lookupStart >= 0);
    const lookupCursor = document.positionAt(lookupStart + "arg(:".length);
    const lookupItems = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        document.uri, lookupCursor);
      return result?.items.some(item => item.label === "trim_blanks") && result.items;
    }, "typed generated get_by argument");
    assert.deepEqual(lookupItems.map(item => item.label), ["trim_blanks"]);
    assert.equal(lookupItems[0].insertText, ":trim_blanks");
    outcome.typedLookupArgument = lookupItems[0].label;

    const pipelineDocument = await open("pipeline.spark");
    const pipelineEditor = await vscode.window.showTextDocument(pipelineDocument);
    const sectionEnd = pipelineDocument.getText().indexOf("  end\n  use_options");
    assert(sectionEnd >= 0);
    const pipelineSectionEnd = pipelineDocument.positionAt(sectionEnd);
    assert(await pipelineEditor.edit(edit => edit.insert(pipelineSectionEnd,
      "    pipeline :test do\n\n    end\n")));
    const pipelineDiagnostics = () => vscode.languages.getDiagnostics(pipelineDocument.uri)
      .filter(item => item.source === "Ash Spark");
    const duplicate = await until(() => pipelineDiagnostics().find(
      item => item.message.startsWith("Duplicate pipeline")
    ), "warning for the unsaved duplicate pipeline");
    assert(pipelineDocument.isDirty);
    assert.equal(duplicate.severity, vscode.DiagnosticSeverity.Warning);
    assert.equal(duplicate.range.start.line, pipelineSectionEnd.line);
    assert.equal(pipelineDocument.getText(duplicate.range), ":test");
    outcome.duplicatePipelineWarning = duplicate.message;

    const fragmentDocument = await open("pipeline_fragment.spark");
    const overridingPipelineWarning = () => vscode.languages.getDiagnostics(fragmentDocument.uri)
      .find(item => item.source === "Ash Spark" &&
        item.severity === vscode.DiagnosticSeverity.Warning &&
        item.message.startsWith("Duplicate pipeline"));
    const fragmentWarning = await until(overridingPipelineWarning,
      "duplicate pipeline warning in the attached fragment");
    assert.equal(fragmentDocument.getText(fragmentWarning.range), ":fragment");
    outcome.fragmentPipelineWarning = fragmentDocument.getText(fragmentWarning.range);
    const hostReference = "pipe_through :foo";
    const hostReferenceOffset = fragmentDocument.getText().indexOf(hostReference);
    assert(hostReferenceOffset >= 0);
    const hostPosition = fragmentDocument.positionAt(hostReferenceOffset + hostReference.length);
    const hostCompletion = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        fragmentDocument.uri, hostPosition);
      return results?.items.find(item => item.label === ":foobar" && item.range instanceof vscode.Range);
    }, "host pipeline completion in a fragment action");
    assert.equal(fragmentDocument.getText(hostCompletion.range), ":foobar");
    const hostHover = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeHoverProvider",
        fragmentDocument.uri, hostPosition);
      return results?.find(item =>
        item.contents.some(content => content.value.includes("The resource pipeline.")));
    }, "host pipeline hover in a fragment action");
    assert.equal(fragmentDocument.getText(hostHover.range), ":foobar");
    outcome.fragmentActionPipeline = hostCompletion.label;

    const fragmentEdit = new vscode.WorkspaceEdit();
    fragmentEdit.replace(fragmentDocument.uri, hostHover.range, "@selected_pipeline");
    assert(await vscode.workspace.applyEdit(fragmentEdit));
    const hostPipeline = pipelineDocument.getText().indexOf("pipeline :foobar") + "pipeline ".length;
    assert(hostPipeline >= "pipeline ".length);
    const hostPipelineRange = new vscode.Range(pipelineDocument.positionAt(hostPipeline),
      pipelineDocument.positionAt(hostPipeline + ":foobar".length));
    assert(await pipelineEditor.edit(edit => edit.replace(hostPipelineRange, ":renamed")));
    const missingHostPipeline = () => vscode.languages.getDiagnostics(fragmentDocument.uri)
      .find(item => item.source === "Ash Spark" && item.severity === vscode.DiagnosticSeverity.Error &&
        item.message.includes("no pipeline named `foobar` exists on resource `EditorSmoke.Pipelines`"));
    const missingPipeline = await until(missingHostPipeline, "host-specific missing pipeline error");
    assert.equal(fragmentDocument.getText(missingPipeline.range), "@selected_pipeline");
    outcome.missingFragmentPipelineToken = fragmentDocument.getText(missingPipeline.range);
    const renamedPipelineRange = new vscode.Range(pipelineDocument.positionAt(hostPipeline),
      pipelineDocument.positionAt(hostPipeline + ":renamed".length));
    assert(await pipelineEditor.edit(edit => edit.replace(renamedPipelineRange, ":foobar")));
    await until(() => !missingHostPipeline(), "fragment error to clear after restoring its host pipeline");

    const reference = "pipe_through [:test, :";
    const fragment = pipelineDocument.positionAt(pipelineDocument.getText().indexOf(reference) + reference.length);
    const fragmentHover = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeHoverProvider",
        pipelineDocument.uri, fragment);
      return results?.find(item =>
        item.contents.some(content => content.value.includes("Normalize input from the attached fragment.")));
    }, "attached fragment pipeline description hover");
    assert.equal(pipelineDocument.getText(fragmentHover.range), ":fragment");
    outcome.fragmentPipelineHover = true;

    assert(await pipelineEditor.edit(edit => edit.replace(duplicate.range, ":other")));
    await until(() => !pipelineDiagnostics().some(item => item.message.startsWith("Duplicate pipeline")),
      "duplicate pipeline warning to clear after renaming");

    const localPipeline = "pipeline ";
    const localName = pipelineDocument.getText().indexOf(localPipeline + ":fragment") + localPipeline.length;
    const localNameRange = new vscode.Range(pipelineDocument.positionAt(localName),
      pipelineDocument.positionAt(localName + ":fragment".length));
    assert(await pipelineEditor.edit(edit => edit.replace(localNameRange, ":local")));
    await until(() => !overridingPipelineWarning(), "fragment warning to clear after renaming the local pipeline");

    const validation = "validate present([";
    const validationOffset = pipelineDocument.getText().indexOf(validation);
    assert(validationOffset >= 0);
    const fieldOffset = validationOffset + validation.length;
    const field = new vscode.Range(pipelineDocument.positionAt(fieldOffset),
      pipelineDocument.positionAt(fieldOffset + ":version".length));
    assert(await pipelineEditor.edit(edit => edit.replace(field, ":versoin")));
    const presenceWarning = () => pipelineDiagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message === "Unknown attribute or argument :versoin in action :test.");
    const unknownField = await until(presenceWarning, "misspelled field in an unsaved presence validation");
    assert.equal(pipelineDocument.getText(unknownField.range), ":versoin");
    outcome.presenceWarningToken = pipelineDocument.getText(unknownField.range);
    assert(await pipelineEditor.edit(edit => edit.replace(unknownField.range, ":version")));
    await until(() => !presenceWarning(), "presence warning to clear after correcting the field");

    const nestedGuard = "absent(:guard_field)";
    const nestedOffset = pipelineDocument.getText().indexOf(nestedGuard);
    assert(nestedOffset >= 0);
    const guardFieldOffset = nestedOffset + "absent(".length;
    const guardFieldRange = new vscode.Range(pipelineDocument.positionAt(guardFieldOffset),
      pipelineDocument.positionAt(guardFieldOffset + ":guard_field".length));
    assert(await pipelineEditor.edit(edit => edit.replace(guardFieldRange, ":gaurd_field")));
    const nestedPresenceWarning = () => pipelineDiagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message === "Unknown attribute or argument :gaurd_field in action :test.");
    const unknownGuardField = await until(nestedPresenceWarning, "misspelled field in a nested guard");
    assert.equal(pipelineDocument.getText(unknownGuardField.range), ":gaurd_field");
    outcome.nestedPresenceWarningToken = pipelineDocument.getText(unknownGuardField.range);
    assert(await pipelineEditor.edit(edit => edit.replace(unknownGuardField.range, ":guard_field")));
    await until(() => !nestedPresenceWarning(), "nested guard warning to clear after correcting the field");

    const confirmFirst = "validate confirm(:guard_field, ";
    const confirmOffset = pipelineDocument.getText().indexOf(confirmFirst);
    assert(confirmOffset >= 0);
    const confirmationOffset = confirmOffset + confirmFirst.length;
    const confirmationRange = new vscode.Range(pipelineDocument.positionAt(confirmationOffset),
      pipelineDocument.positionAt(confirmationOffset + ":confirmation".length));
    assert(await pipelineEditor.edit(edit => edit.replace(confirmationRange, ":confirmaton")));
    const confirmationWarning = () => pipelineDiagnostics().find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message === "Unknown attribute or argument :confirmaton in action :test.");
    const unknownConfirmation = await until(confirmationWarning, "misspelled confirmation operand");
    assert.equal(pipelineDocument.getText(unknownConfirmation.range), ":confirmaton");
    outcome.confirmationWarningToken = pipelineDocument.getText(unknownConfirmation.range);
    assert(await pipelineEditor.edit(edit => edit.replace(unknownConfirmation.range, ":confirmation")));
    await until(() => !confirmationWarning(), "confirmation warning to clear after correcting the operand");

    const readValidation = "validate present(:search_term)";
    const readOffset = pipelineDocument.getText().indexOf(readValidation);
    assert(readOffset >= 0);
    const readArgumentPosition = pipelineDocument.positionAt(readOffset + "validate present(".length);
    const presenceCompletion = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        pipelineDocument.uri, readArgumentPosition);
      return results?.items.some(item => item.label === ":search_term") && results.items;
    }, "presence completion with read action arguments");
    const presenceSymbols = presenceCompletion.map(item => item.label)
      .filter(label => typeof label === "string" && label.startsWith(":"));
    assert.deepEqual(presenceSymbols, [":search_term"]);
    outcome.presenceCompletion = presenceSymbols[0];

    const resourceValidation = "validate absent(:search_term), on: :read";
    const resourceOffset = pipelineDocument.getText().indexOf(resourceValidation);
    assert(resourceOffset >= 0);
    const resourceArgumentStart = resourceOffset + "validate absent(".length;
    const resourceArgumentRange = new vscode.Range(pipelineDocument.positionAt(resourceArgumentStart),
      pipelineDocument.positionAt(resourceArgumentStart + ":search_term".length));
    assert(await pipelineEditor.edit(edit => edit.replace(resourceArgumentRange, ":")));
    const resourceArgumentPosition = pipelineDocument.positionAt(resourceArgumentStart + 1);
    const resourceCompletion = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        pipelineDocument.uri, resourceArgumentPosition);
      return results?.items.some(item => item.label === ":search_term") && results.items;
    }, "resource-wide presence completion scoped to read actions");
    const resourceSymbols = resourceCompletion.map(item => item.label)
      .filter(label => typeof label === "string" && label.startsWith(":"));
    assert.deepEqual(resourceSymbols, [":search_term"]);
    outcome.resourceValidationCompletion = resourceSymbols[0];
    const partialArgumentRange = new vscode.Range(pipelineDocument.positionAt(resourceArgumentStart),
      resourceArgumentPosition);
    assert(await pipelineEditor.edit(edit => edit.replace(partialArgumentRange, ":search_term")));

    const relationshipDocument = await open("relationship_reads.spark");
    const relationshipEditor = await vscode.window.showTextDocument(relationshipDocument);
    const unknownRelationshipRead = () => vscode.languages.getDiagnostics(relationshipDocument.uri)
      .find(item => item.source === "Ash Spark" && item.message.includes("has no read action"));
    const readWarning = await until(unknownRelationshipRead, "relationship read action warning");
    assert.equal(readWarning.severity, vscode.DiagnosticSeverity.Warning);
    assert.equal(relationshipDocument.getText(readWarning.range), ":recnt");
    const readItems = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        relationshipDocument.uri, readWarning.range.start);
      return result?.items.some(item => item.label === ":recent") && result.items;
    }, "destination read action completion");
    assert.deepEqual(readItems.map(item => item.label), [":read", ":recent"]);
    assert(await relationshipEditor.edit(edit => edit.replace(readWarning.range, ":recent")));
    await until(() => !unknownRelationshipRead(), "relationship warning to clear after choosing the action");
    const unknownRelationshipInput = () => vscode.languages.getDiagnostics(relationshipDocument.uri)
      .find(item => item.source === "Ash Spark" && item.message.includes("Unknown argument :minimun"));
    const inputWarning = await until(unknownRelationshipInput, "relationship read argument warning");
    assert.equal(inputWarning.severity, vscode.DiagnosticSeverity.Warning);
    assert.equal(relationshipDocument.getText(inputWarning.range), "minimun");

    const argumentMap = "read_action_arguments %{";
    const argumentMapOffset = relationshipDocument.getText().indexOf(argumentMap);
    assert(argumentMapOffset >= 0);
    const readInputs = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        relationshipDocument.uri, relationshipDocument.positionAt(argumentMapOffset + argumentMap.length));
      return result?.items.some(item => item.label === "minimum") && result.items;
    }, "destination read action argument completion");
    assert.deepEqual(readInputs.map(item => item.label), ["enabled?", "minimum"]);
    assert(await relationshipEditor.edit(edit => edit.replace(inputWarning.range, "minimum")));
    await until(() => !unknownRelationshipInput(), "relationship warning to clear after correcting the argument");
    outcome.relationshipReadCompletion = [":recent", "minimum"];
    outcome.relationshipReadArgumentWarning = "minimun";

    const keyStart = relationshipDocument.positionAt(argumentMapOffset + argumentMap.length);
    const keyEnd = keyStart.translate(0, "minimum:".length);
    assert(await relationshipEditor.edit(edit => edit.replace(new vscode.Range(keyStart, keyEnd), '"minimum" =>')));
    const invalidRelationshipKey = () => vscode.languages.getDiagnostics(relationshipDocument.uri)
      .find(item => item.source === "Ash Spark" && item.message.includes("invalid value for map key"));
    const keyError = await until(invalidRelationshipKey, "native relationship map key error");
    assert.equal(keyError.severity, vscode.DiagnosticSeverity.Error);
    assert.equal(relationshipDocument.getText(keyError.range), '"minimum"');
    const arrowEnd = keyError.range.end.translate(0, " =>".length);
    assert(await relationshipEditor.edit(edit => edit.replace(new vscode.Range(keyError.range.start, arrowEnd), "minimum:")));
    await until(() => !invalidRelationshipKey(), "relationship key error to clear after correcting the map");
    outcome.relationshipReadArgumentKeyError = '"minimum"';

    const valueStart = keyStart.translate(0, "minimum: ".length);
    const valueEnd = valueStart.translate(0, 1);
    assert(await relationshipEditor.edit(edit => edit.replace(new vscode.Range(valueStart, valueEnd), '"many"')));
    const invalidRelationshipValue = () => vscode.languages.getDiagnostics(relationshipDocument.uri)
      .find(item => item.source === "Ash Spark" && item.message.includes("Invalid value for argument :minimum"));
    const valueWarning = await until(invalidRelationshipValue, "relationship read argument cast warning");
    assert.equal(valueWarning.severity, vscode.DiagnosticSeverity.Warning);
    assert.equal(relationshipDocument.getText(valueWarning.range), '"many"');
    assert(await relationshipEditor.edit(edit => edit.replace(valueWarning.range, '"4"')));
    await until(() => !invalidRelationshipValue(), "relationship value warning to clear for a castable string");
    outcome.relationshipReadArgumentValueWarning = '"many"';

    const booleanInput = "enabled?: ";
    const booleanInputOffset = relationshipDocument.getText().indexOf(booleanInput);
    assert(booleanInputOffset >= 0);
    const relationshipValues = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        relationshipDocument.uri, relationshipDocument.positionAt(booleanInputOffset + booleanInput.length));
      const labels = result?.items.map(item => item.label);
      return labels?.includes("true") && labels.includes("false") && labels;
    }, "typed relationship read argument value completion");
    assert.deepEqual([...relationshipValues].sort(), ["false", "true"]);
    outcome.relationshipReadArgumentValues = relationshipValues;

    const inheritedInputWarning = () => vscode.languages.getDiagnostics(relationshipDocument.uri)
      .find(item => item.source === "Ash Spark" && item.message.includes("Unknown argument :minimumm for read action :recent"));
    const inheritedWarning = await until(inheritedInputWarning, "inherited relationship argument warning");
    assert.equal(inheritedWarning.severity, vscode.DiagnosticSeverity.Warning);
    assert.equal(relationshipDocument.getText(inheritedWarning.range), "minimumm");
    const inheritedRelationshipInputs = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        relationshipDocument.uri, inheritedWarning.range.start);
      return result?.items.some(item => item.label === "minimum") && result.items;
    }, "inherited relationship argument completion");
    assert.deepEqual(inheritedRelationshipInputs.map(item => item.label), ["enabled?", "minimum"]);
    assert(await relationshipEditor.edit(edit => edit.replace(inheritedWarning.range, "minimum")));
    await until(() => !inheritedInputWarning(), "inherited argument warning to clear after fixing the key");
    outcome.inheritedRelationshipArgument = "minimum";

    const circularThroughWarnings = () => vscode.languages.getDiagnostics(relationshipDocument.uri)
      .filter(item => item.source === "Ash Spark" && item.message.includes("Circular through relationship path"));
    const cycleWarning = await until(() => circularThroughWarnings().find(item =>
      relationshipDocument.lineAt(item.range.start.line).text.trim() === "through [:circular_owner]"),
      "circular relationship warning on the authored hop");
    assert.equal(cycleWarning.severity, vscode.DiagnosticSeverity.Warning);
    assert.equal(relationshipDocument.getText(cycleWarning.range), ":circular_owner");
    const nonCircularOptions = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        relationshipDocument.uri, cycleWarning.range.start);
      return result?.items.some(item => item.label === ":physical_owner") && result.items;
    }, "non-circular through hop completion");
    assert(!nonCircularOptions.some(item => [":circular_owner", ":relay_owner"].includes(item.label)));
    assert(await relationshipEditor.edit(edit => edit.replace(cycleWarning.range, ":physical_owner")));
    await until(() => circularThroughWarnings().length === 0, "circular relationship warnings to clear");
    outcome.circularThroughWarning = ":circular_owner";



    const mappingDocument = await open("signal_mappings.spark");
    const mappingEditor = await vscode.window.showTextDocument(mappingDocument);
    const emit = "emit EditorSmoke.MappingEvents, :renamed";
    const emitOffset = mappingDocument.getText().indexOf(emit);
    assert(emitOffset >= 0);
    const signalHover = await until(async () => {
      const position = mappingDocument.positionAt(emitOffset + emit.length - 1);
      const results = await vscode.commands.executeCommand("vscode.executeHoverProvider", mappingDocument.uri, position);
      return results?.find(item => item.contents.some(content => content.value.includes("Published when a title changes.")));
    }, "signal declaration hover at an emit reference");
    assert.equal(mappingDocument.getText(signalHover.range), ":renamed");
    assert(signalHover.contents.some(content => content.value.includes("argument :old_title, :string")));
    outcome.signalReferenceHover = true;

    const previousWarning = () => vscode.languages.getDiagnostics(mappingDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning && item.message.includes("previous(:titl)"));
    const previousDiagnostic = await until(previousWarning, "warning on the previous field in a signal mapping");
    assert.equal(mappingDocument.getText(previousDiagnostic.range), ":titl");
    assert(await mappingEditor.edit(edit => edit.replace(previousDiagnostic.range, ":title")));
    await until(() => !previousWarning(), "the previous-field warning to clear on edit");

    const tuple = "fields [{:title, :";
    const tupleOffset = mappingDocument.getText().indexOf(tuple);
    assert(tupleOffset >= 0);
    const mappingFields = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        mappingDocument.uri, mappingDocument.positionAt(tupleOffset + tuple.length));
      return result?.items.some(item => item.label === ":title") && result.items.map(item => item.label);
    }, "source fields in a signal mapping tuple");
    assert.deepEqual(mappingFields, [":id", ":title"]);
    outcome.signalMappingRanges = true;

    const emitBodyStart = new vscode.Position(mappingDocument.positionAt(tupleOffset).line, 0);
    const modeLine = "        dynamic? true\n";
    assert(await mappingEditor.edit(edit => edit.insert(emitBodyStart, modeLine)));
    const dynamicWarning = () => vscode.languages.getDiagnostics(mappingDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message.includes("can't be used with") && item.message.includes("dynamic?: true"));
    const conflict = await until(dynamicWarning, "warning on the conflicting dynamic emit option");
    assert.equal(mappingDocument.getText(conflict.range), "fields");
    assert(await mappingEditor.edit(edit => edit.delete(new vscode.Range(emitBodyStart, emitBodyStart.translate(1, 0)))));
    await until(() => !dynamicWarning(), "dynamic emit warning to clear on edit");
    outcome.signalDynamicOptionWarning = "fields";

    const invalidPayload = () => vscode.languages.getDiagnostics(mappingDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message.includes("payload field :attempts"));
    const payloadWarning = await until(invalidPayload, "warning on a literal signal payload");
    assert.equal(mappingDocument.getText(payloadWarning.range), '"invalid-count"');
    assert(await mappingEditor.edit(edit => edit.replace(payloadWarning.range, "arg(:retry_count)")));
    await until(() => !invalidPayload(), "the signal payload warning to clear on edit");
    outcome.signalPayloadWarning = true;

    const payloadArgumentCall = "arg(:";
    const payloadArgumentOffset = mappingDocument.getText().indexOf(payloadArgumentCall);
    assert(payloadArgumentOffset >= 0);
    const payloadArgumentItems = await until(async () => {
      const position = mappingDocument.positionAt(payloadArgumentOffset + payloadArgumentCall.length);
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider", mappingDocument.uri, position);
      return result?.items.some(item => item.label === "retry_count") && result.items;
    }, "signal payload action argument completion");
    assert.deepEqual(payloadArgumentItems.map(item => item.label), ["retry_count"]);
    outcome.signalPayloadArgumentCompletion = payloadArgumentItems[0].label;

    const booleanAssignment = "confirmed?: ";
    const booleanOffset = mappingDocument.getText().indexOf(booleanAssignment);
    assert(booleanOffset >= 0);
    const booleanValues = await until(async () => {
      const position = mappingDocument.positionAt(booleanOffset + booleanAssignment.length);
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider", mappingDocument.uri, position);
      const labels = result?.items.map(item => item.label);
      return labels?.includes("true") && labels.includes("false") && labels;
    }, "typed boolean signal payload completion");
    for (const helper of ["arg", "actor", "previous"]) assert(booleanValues.includes(helper));
    outcome.signalPayloadValueCompletion = true;

    const pubSubWarning = () => vscode.languages.getDiagnostics(mappingDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning && item.message.includes("Unknown PubSub topic field"));
    const pubSubDiagnostic = await until(pubSubWarning, "warning on a PubSub topic field");
    assert.equal(mappingDocument.getText(pubSubDiagnostic.range), ":unknown_topic_field");
    assert(await mappingEditor.edit(edit => edit.replace(pubSubDiagnostic.range, ":title")));
    await until(() => !pubSubWarning(), "the PubSub topic warning to clear on edit");
    outcome.pubSubTopicWarning = true;

    const exclusionWarning = () => vscode.languages.getDiagnostics(mappingDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning && item.message.includes("Unknown PubSub exclusion"));
    const exclusion = await until(exclusionWarning, "warning on an unknown PubSub exclusion");
    assert.equal(mappingDocument.getText(exclusion.range), ":renmae");
    assert(await mappingEditor.edit(edit => edit.replace(exclusion.range, ":rename")));
    await until(() => !exclusionWarning(), "the PubSub exclusion warning to clear on edit");
    outcome.pubSubExclusionWarning = true;

    const publication = "publish :";
    const publicationOffset = mappingDocument.getText().indexOf(publication);
    assert(publicationOffset >= 0);
    const publicationPosition = mappingDocument.positionAt(publicationOffset + publication.length);
    const actionLabels = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        mappingDocument.uri, publicationPosition);
      const labels = result?.items.map(item => item.label);
      return labels?.includes(":observe") && labels;
    }, "named PubSub publication completing a read action");
    assert(actionLabels.includes(":rename"));
    outcome.pubSubReadCompletion = true;

    await open("signal_listener_resource.spark");
    const listenerDocument = await open("signal_listener.spark");
    const listenerEditor = await vscode.window.showTextDocument(listenerDocument, {preview: false});
    const listenerLookupWarning = () => vscode.languages.getDiagnostics(listenerDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning && item.message.includes("is not a read action"));
    const lookupWarning = await until(listenerLookupWarning, "invalid listener lookup action");
    assert.equal(listenerDocument.getText(lookupWarning.range), ":record");
    const listenerActionLabels = async (option, expected) => {
      const offset = listenerDocument.getText().indexOf(option);
      assert(offset >= 0);
      const position = listenerDocument.positionAt(offset + option.length);
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        listenerDocument.uri, position);
      const labels = result?.items.map(item => item.label);
      return labels?.includes(expected) && labels;
    };
    const listenerTargets = await until(() => listenerActionLabels(", action: :", ":store"),
      "listener action completion");
    assert.deepEqual(listenerTargets, [":collect", ":record", ":store"]);
    const lookupActions = await until(() => listenerActionLabels(", read_action: :", ":observe"),
      "listener lookup action completion");
    assert.deepEqual(lookupActions, [":observe"]);
    assert(await listenerEditor.edit(edit => edit.replace(lookupWarning.range, ":observe")));
    await until(() => !listenerLookupWarning(), "the listener lookup warning to clear on edit");
    outcome.signalListenerActions = {targets: listenerTargets, lookups: lookupActions, warning: ":record"};

    const listenerArgumentWarning = () => vscode.languages.getDiagnostics(listenerDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning && item.message.includes("must accept an argument"));
    const argumentWarning = await until(listenerArgumentWarning, "invalid generic listener argument");
    assert.equal(listenerDocument.getText(argumentWarning.range), ":missing");
    const listenerArguments = await until(() => listenerActionLabels(", argument: :", ":events"),
      "batch listener argument completion");
    assert.deepEqual(listenerArguments, [":events"]);
    assert(await listenerEditor.edit(edit => edit.replace(argumentWarning.range, ":events")));
    await until(() => !listenerArgumentWarning(), "the listener argument warning to clear on edit");
    outcome.signalListenerBatchArgument = listenerArguments[0];

    const listenerWarning = message => vscode.languages.getDiagnostics(listenerDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning && item.message.includes(message));
    const configuredArgument = "argument: :events";
    const listenerEndOffset = listenerDocument.getText().indexOf(configuredArgument);
    assert(listenerEndOffset >= 0);
    const listenerEnd = listenerDocument.positionAt(listenerEndOffset + configuredArgument.length);
    assert(await listenerEditor.edit(edit => edit.insert(listenerEnd, ", delivery: String.Chars")));
    const deliveryWarning = await until(() => listenerWarning("does not implement"), "invalid delivery module warning");
    assert.equal(listenerDocument.getText(deliveryWarning.range), "String.Chars");
    assert(await listenerEditor.edit(edit => edit.delete(new vscode.Range(listenerEnd, deliveryWarning.range.end))));

    const duplicateListener = "\n      on :renamed, :collect";
    assert(await listenerEditor.edit(edit => edit.insert(listenerEnd, duplicateListener)));
    const duplicateWarning = await until(() => listenerWarning("Listener names must be unique"), "duplicate listener warning");
    assert.equal(listenerDocument.getText(duplicateWarning.range), ":collect");
    assert.equal(duplicateWarning.range.start.line, listenerEnd.line + 1);
    assert(await listenerEditor.edit(edit => edit.delete(new vscode.Range(
      listenerEnd, listenerDocument.positionAt(listenerDocument.offsetAt(listenerEnd) + duplicateListener.length)))));
    outcome.signalListenerWarningTokens = ["String.Chars", ":collect"];

    const updateOptions = await until(
      () => listenerActionLabels("on :renamed, :receive, ", "read_action"), "update listener options");
    assert.deepEqual(updateOptions, ["action", "args", "delivery", "description", "get_by", "inputs", "read_action"]);
    const genericOptions = await until(
      () => listenerActionLabels("on :renamed, :collect, ", "batch?"), "generic listener options");
    assert.deepEqual(genericOptions, ["action", "argument", "batch?", "delivery", "description"]);
    outcome.signalListenerOptions = {update: updateOptions, generic: genericOptions};

    const inheritedInputs = await until(
      () => listenerActionLabels("inputs: [", "title"), "inputs from the listener fragment's resource");
    assert.deepEqual([...inheritedInputs].sort(), [":title", "title"]);
    const inheritedArgs = await until(
      () => listenerActionLabels("args: [", "search"), "read arguments from the listener fragment's resource");
    assert.deepEqual(inheritedArgs, ["search"]);
    const inheritedFields = await until(
      () => listenerActionLabels("get_by: [", "id"), "lookup fields from the listener fragment's resource");
    assert.deepEqual([...inheritedFields].sort(), [":title", "id", "title"]);
    outcome.signalFragmentMappings = {inputs: inheritedInputs, args: inheritedArgs, getBy: inheritedFields};

    for (const [target, prefix, name, description, field = name] of [
      [mappingDocument, "fields [{", ":title", "The title after the rename."],
      [listenerDocument, "args: [search: ", ":old_title", "The title before the rename."],
      [mappingDocument, "confirmed?: false, ", '"display-title"', "The title as displayed.", ':"display-title"'],
      [listenerDocument, "title: ", ':"display-title"', "The title as displayed."]
    ]) {
      const offset = target.getText().indexOf(prefix + name);
      assert(offset >= 0);
      const position = target.positionAt(offset + prefix.length + 1);
      const result = await until(async () => {
        const items = await vscode.commands.executeCommand("vscode.executeHoverProvider", target.uri, position);
        return items?.find(item => item.contents.some(content => content.value.includes(description)));
      }, "hover for a mapped signal field");
      assert.equal(target.getText(result.range), name);
      assert(result.contents.some(content => content.value.includes("signal field " + field + ", :string")));
    }
    outcome.signalMappingHover = true;

    for (const [target, prefix, name, detail, description] of [
      [mappingDocument, "fields [{:title, ", ":title", "attribute :title, :string", "The title stored on the resource."],
      [listenerDocument, "args: [", "search", "argument :search, :string", "The listener lookup term."]
    ]) {
      const offset = target.getText().indexOf(prefix + name);
      assert(offset >= 0);
      const position = target.positionAt(offset + prefix.length + 1);
      const result = await until(async () => {
        const items = await vscode.commands.executeCommand("vscode.executeHoverProvider", target.uri, position);
        return items?.find(item => item.contents.some(content => content.value.includes(description)));
      }, "hover for a resource-side signal mapping field");
      assert.equal(target.getText(result.range), name);
      assert(result.contents.some(content => content.value.includes(detail)));
    }
    outcome.signalMappingResourceHover = true;

    const returnMapping = "fields: [old_title: :";
    const returnOffset = mappingDocument.getText().indexOf(returnMapping) + returnMapping.length;
    assert(returnOffset >= returnMapping.length);
    const returnFieldPosition = mappingDocument.positionAt(returnOffset);
    const resultCompletion = await until(async () => {
      const result = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider", mappingDocument.uri, returnFieldPosition);
      return result?.items.some(item => item.label === ":headline") && result.items.map(item => item.label);
    }, "generic action result field completion");
    assert.deepEqual(resultCompletion, [":headline"]);
    const resultHover = await until(async () => {
      const items = await vscode.commands.executeCommand("vscode.executeHoverProvider", mappingDocument.uri, returnFieldPosition);
      return items?.find(item => item.contents.some(content => content.value.includes("Headline returned by the action.")));
    }, "generic action result field hover");
    assert.equal(mappingDocument.getText(resultHover.range), ":headline");
    assert(resultHover.contents.some(content => content.value.includes("result field :headline, :string")));
    outcome.signalResultField = ":headline";

    const undeclaredResultField = () => vscode.languages.getDiagnostics(mappingDocument.uri)
      .find(item => item.severity === vscode.DiagnosticSeverity.Warning &&
        item.message.includes("is not declared on the return type of action :preview"));
    const editResultField = (range, text) => {
      const edit = new vscode.WorkspaceEdit();
      edit.replace(mappingDocument.uri, range, text);
      return vscode.workspace.applyEdit(edit);
    };
    assert(await editResultField(resultHover.range, ":headlien"));
    const resultWarning = await until(undeclaredResultField, "warning for a misspelled typed return field");
    assert.equal(mappingDocument.getText(resultWarning.range), ":headlien");
    assert(await editResultField(resultWarning.range, ":headline"));
    await until(() => !undeclaredResultField(), "the typed return field warning to clear");
    outcome.signalResultFieldWarning = ":headlien";

    const dottedScopeDocument = await open("dotted_scope.spark");
    for (const [prefix, expected] of [
      ["parent(ref(:", ":title"], [")), ref(:", ":name"], ["author.if(ref(:", ":active?"]
    ]) {
      const offset = dottedScopeDocument.getText().indexOf(prefix);
      assert(offset >= 0);
      const labels = await until(async () => {
        const response = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
          dottedScopeDocument.uri, dottedScopeDocument.positionAt(offset + prefix.length));
        const fields = response?.items.filter(item => item.kind === vscode.CompletionItemKind.Field);
        return fields?.length && fields.map(item => item.label);
      }, "dotted expression scope completion for " + expected);
      assert.deepEqual(labels, [expected]);
    }
    outcome.dottedScopeCompletion = true;

    for (const receiver of ["profile.", "author."]) {
      const start = dottedScopeDocument.getText().indexOf(receiver + "contains(");
      assert(start >= 0);
      const containsOffset = start + receiver.length;
      const expressionHover = await until(async () => {
        const results = await vscode.commands.executeCommand("vscode.executeHoverProvider",
          dottedScopeDocument.uri, dottedScopeDocument.positionAt(containsOffset + 2));
        return results?.find(item => item.range && dottedScopeDocument.getText(item.range) === "contains");
      }, "documented expression hover for " + receiver + "contains");
      assert(expressionHover.contents.some(item => item.value.includes("contains(:string, :string)")));
      assert(expressionHover.contents.some(item => item.value.includes("first string contains the second")));
    }
    outcome.documentedDottedExpression = true;
    outcome.documentedNestedExpression = true;

    const aggregateDocument = await open("aggregate_types.spark");
    const aggregateOffset = aggregateDocument.getText().indexOf("ref(:any_children)");
    assert(aggregateOffset >= 0);
    const aggregatePosition = aggregateDocument.positionAt(aggregateOffset + "ref(:".length);
    const aggregateFields = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        aggregateDocument.uri, aggregatePosition);
      return results?.items.some(item => item.label === ":any_children") && results.items;
    }, "aggregate result types in reference completion");
    const aggregateLabels = aggregateFields.map(item => item.label);
    assert.deepEqual(aggregateLabels, [
      ":any_children", ":first_visible", ":invalid_reference", ":valid_reference", ":visible"
    ]);
    outcome.typedAggregateFields = aggregateLabels;

    const argumentLabels = async first => {
      const expression = "contains(ref(:" + first + "), ref(:";
      const start = aggregateDocument.getText().indexOf(expression);
      assert(start >= 0);
      const items = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        aggregateDocument.uri, aggregateDocument.positionAt(start + expression.length));
      return items?.items
        .filter(item => item.kind === vscode.CompletionItemKind.Field)
        .map(item => item.label) ?? [];
    };
    const stringArguments = await until(async () => {
      const labels = await argumentLabels("headline");
      return labels.length && labels;
    }, "compatible arguments after ref(:headline)");
    assert.deepEqual(stringArguments, [":first_headline", ":headline"]);
    assert.deepEqual(await argumentLabels("visible"), []);
    const invalidCall = aggregateDocument.getText().indexOf("contains(ref(:visible)");
    const referenceError = await until(() => vscode.languages.getDiagnostics(aggregateDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Error &&
      item.range.start.line === aggregateDocument.positionAt(invalidCall).line &&
      item.message.includes("contains")
    ), "type error for the incompatible first reference");
    assert.equal(aggregateDocument.getText(referenceError.range), "contains");
    outcome.referencesNarrowArguments = true;

    const foreignKeys = await open("foreign_keys.spark");
    const foreignLookupStart = foreignKeys.getText().indexOf("arg(:owner_flag)");
    assert(foreignLookupStart >= 0);
    const foreignLookupPosition = foreignKeys.positionAt(foreignLookupStart + "arg(:".length);
    const foreignLookupArguments = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        foreignKeys.uri, foreignLookupPosition);
      return results?.items.some(item => item.label === "owner_flag") && results.items;
    }, "typed lookup arguments for generated belongs_to foreign keys");
    assert.deepEqual(foreignLookupArguments.map(item => item.label), ["owner_flag"]);
    assert.equal(foreignLookupArguments[0].insertText, ":owner_flag");
    outcome.foreignKeyCompletion = foreignLookupArguments[0].label;

    const temporalDocument = await open("temporal.spark");
    const temporalEditor = await vscode.window.showTextDocument(temporalDocument);
    const unknownTimestamp = () => vscode.languages.getDiagnostics(temporalDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Error && item.message.includes("No such field written_ata"));
    const timestampError = await until(unknownTimestamp, "unknown temporal field inside is_nil");
    assert.equal(temporalDocument.getText(timestampError.range), "written_ata");
    outcome.temporalErrorToken = temporalDocument.getText(timestampError.range);
    assert(await temporalEditor.edit(edit => edit.replace(timestampError.range, "written_at")));
    await until(() => !unknownTimestamp(), "the temporal field error to clear on edit");

    const rangeCall = "range_overlaps(";
    const rangeOffset = temporalDocument.getText().indexOf(rangeCall);
    assert(rangeOffset >= 0);
    const rangePosition = temporalDocument.positionAt(rangeOffset + rangeCall.length);
    const temporalFields = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        temporalDocument.uri, rangePosition);
      const fields = results?.items.filter(item => item.kind === vscode.CompletionItemKind.Field);
      return fields?.length && fields;
    }, "generated period completion inside range_overlaps");
    assert.deepEqual(temporalFields.map(item => item.label), ["valid_at"]);
    outcome.temporalCompletion = temporalFields[0].label;

    const block = await vscode.workspace.openTextDocument({language: "ash-spark", content: "spark 1\nresource EditorSmoke.Block do"});
    const blockEditor = await vscode.window.showTextDocument(block);
    blockEditor.options = {tabSize: 4, insertSpaces: true};
    const end = block.lineAt(1).range.end;
    blockEditor.selection = new vscode.Selection(end, end);
    await vscode.commands.executeCommand("ashSpark.insertBlockEnd");
    assert.equal(block.getText(), "spark 1\nresource EditorSmoke.Block do\n    \nend");
    outcome.blockInsertion = true;
    const {rustBlockPlanner} = require(path.join(extension.extensionPath, "editor-core.cjs"));
    outcome.blockPlanner = rustBlockPlanner ? "Rust WebAssembly" : "JavaScript";

    const quotedValue = await open("quoted_values.spark");
    const quotedAtom = ':"published"';
    const atomOffset = quotedValue.getText().indexOf(quotedAtom);
    assert(atomOffset >= 0);
    const atomPosition = quotedValue.positionAt(atomOffset + ':"pub'.length);
    const atomCompletion = await until(async () => {
      const results = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider",
        quotedValue.uri, atomPosition);
      return results?.items.find(item => item.label === ":published" && item.range instanceof vscode.Range);
    }, "completion while typing a quoted atom");
    assert.equal(quotedValue.getText(atomCompletion.range), quotedAtom);
    assert.equal(atomCompletion.insertText, ":published");
    assert.equal(atomCompletion.filterText, quotedAtom);
    outcome.quotedAtomCompletion = atomCompletion.label;

    const atomicDocument = await open("atomic.spark");
    const atomicEditor = await vscode.window.showTextDocument(atomicDocument);
    const atomicWarning = () => vscode.languages.getDiagnostics(atomicDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message.includes("the attributes `matrix` cannot be updated atomically"));
    const nonAtomic = await until(atomicWarning, "native atomic action warning");
    assert.equal(atomicDocument.getText(nonAtomic.range), ":edit");
    outcome.atomicWarningToken = atomicDocument.getText(nonAtomic.range);
    const accepted = atomicDocument.getText().indexOf("[:matrix]") + 1;
    assert(accepted > 0);
    assert(await atomicEditor.edit(edit => edit.replace(
      new vscode.Range(atomicDocument.positionAt(accepted), atomicDocument.positionAt(accepted + ":matrix".length)),
      ":label"
    )));
    await until(() => !atomicWarning(), "native atomic action warning to clear after editing the inputs");

    const domainDocument = await open("domain_admission.spark");
    const domainEditor = await vscode.window.showTextDocument(domainDocument);
    const domainWarnings = () => vscode.languages.getDiagnostics(domainDocument.uri)
      .filter(item => item.source === "Ash Spark" && item.severity === vscode.DiagnosticSeverity.Warning);
    const unavailable = await until(() => domainWarnings().find(item =>
      item.message.includes("Could not load Ash domain")), "unavailable external domain warning");
    assert.equal(domainDocument.getText(unavailable.range), "EditorSmoke.MissingDomain");
    assert(await domainEditor.edit(edit => edit.replace(unavailable.range, "EditorSmoke.DeniedDomain")));
    const refused = await until(() => domainWarnings().find(item =>
      item.message.includes("domain does not accept this resource")), "domain admission warning");
    assert.equal(domainDocument.getText(refused.range), "EditorSmoke.DeniedDomain");
    assert(await domainEditor.edit(edit => edit.replace(refused.range, "EditorSmoke.OpenDomain")));
    await until(() => domainWarnings().length === 0, "admission warning to clear when switching domains");
    outcome.domainAdmissionRanges = true;

    const relationDocument = await open("relationship_admission.spark");
    const relationEditor = await vscode.window.showTextDocument(relationDocument);
    const relationshipWarning = () => vscode.languages.getDiagnostics(relationDocument.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Warning &&
      item.message.includes("in relationship `:entries` is not accepted by domain"));
    const rejectedRelationship = await until(relationshipWarning, "relationship domain admission warning");
    assert.equal(relationDocument.getText(rejectedRelationship.range), "EditorSmoke.RelationReject");
    assert(await relationEditor.edit(edit =>
      edit.replace(rejectedRelationship.range, "EditorSmoke.RelationAccept")));
    await until(() => !relationshipWarning(), "relationship admission warning to clear on edit");
    outcome.relationshipAdmissionRange = true;

    const tenantAggregate = await open("tenant_aggregate.spark");
    const tenantEditor = await vscode.window.showTextDocument(tenantAggregate);
    const aggregateError = () => vscode.languages.getDiagnostics(tenantAggregate.uri).find(item =>
      item.severity === vscode.DiagnosticSeverity.Error &&
      item.message.includes("Aggregate `across_tenants` uses `multitenancy: :bypass`"));
    const invalidBypass = await until(aggregateError, "unsupported aggregate multitenancy bypass");
    assert.equal(tenantAggregate.getText(invalidBypass.range), ":bypass");
    const line = tenantAggregate.lineAt(invalidBypass.range.start.line);
    const optionStart = line.text.indexOf(", multitenancy:");
    assert(optionStart >= 0);
    assert(await tenantEditor.edit(edit => edit.delete(new vscode.Range(
      line.lineNumber, optionStart, line.lineNumber, invalidBypass.range.end.character
    ))));
    await until(() => !aggregateError(), "multitenancy bypass error to clear on edit");
    outcome.aggregateBypassRange = true;

    const aggregateTarget = await open("aggregate_target.spark");
    const targetEditor = await vscode.window.showTextDocument(aggregateTarget);
    const targetIssues = () => vscode.languages.getDiagnostics(aggregateTarget.uri).filter(item =>
      item.message.includes("No such resource EditorSmoke.UnknownTarget"));
    const missingTargets = await until(() => {
      const items = targetIssues();
      return items.length === 2 && items;
    }, "unavailable named and inline aggregate targets");
    assert.deepEqual(missingTargets.map(item => item.severity).sort(),
      [vscode.DiagnosticSeverity.Error, vscode.DiagnosticSeverity.Warning]);
    assert(missingTargets.every(item => aggregateTarget.getText(item.range) === "EditorSmoke.UnknownTarget"));
    const namedTarget = missingTargets.find(item => item.severity === vscode.DiagnosticSeverity.Warning);
    await until(async () => {
      const completion = await vscode.commands.executeCommand(
        "vscode.executeCompletionItemProvider", aggregateTarget.uri, namedTarget.range.start);
      return completion?.items.some(item => item.label === "EditorSmoke.KnownTarget");
    }, "completion for a valid unrelated aggregate target");
    assert(await targetEditor.edit(edit => {
      for (const issue of missingTargets) edit.replace(issue.range, "EditorSmoke.KnownTarget");
    }));
    await until(() => targetIssues().length === 0, "aggregate target diagnostics to clear after fixing both targets");
    outcome.aggregateTargetRanges = true;

    const aggregateRead = await open("aggregate_read_action.spark");
    const aggregateReadEditor = await vscode.window.showTextDocument(aggregateRead);
    const aggregateReadWarning = () => vscode.languages.getDiagnostics(aggregateRead.uri).find(item =>
      item.message.includes("aggregating without a primary read action"));
    const missingRead = await until(aggregateReadWarning, "aggregate target with no primary read");
    assert.equal(missingRead.severity, vscode.DiagnosticSeverity.Warning);
    assert.equal(aggregateRead.getText(missingRead.range), "EditorSmoke.AggregateReadTarget");
    const option = ", read_action: ";
    const position = missingRead.range.end;
    assert(await aggregateReadEditor.edit(edit => edit.insert(position, option)));
    const actionPosition = position.translate(0, option.length);
    const available = await until(async () => {
      const results = await vscode.commands.executeCommand(
        "vscode.executeCompletionItemProvider", aggregateRead.uri, actionPosition);
      return results?.items.some(item => item.label === ":selected") && results.items;
    }, "non-primary aggregate read action completion");
    assert.deepEqual(available.map(item => item.label).sort(), [":alternate", ":selected"]);
    assert(await aggregateReadEditor.edit(edit => edit.insert(actionPosition, ":selected")));
    await until(() => !aggregateReadWarning(), "aggregate read action warning to clear after selecting an explicit action");
    outcome.aggregateReadActionRange = true;

    const aggregatePath = await open("aggregate_read_path.spark");
    const aggregatePathEditor = await vscode.window.showTextDocument(aggregatePath);
    const pathIssues = () => vscode.languages.getDiagnostics(aggregatePath.uri).filter(item =>
      item.message.includes("aggregating without a primary read action"));
    const missingHop = await until(() => {
      const items = pathIssues();
      return items.length === 2 && items;
    }, "missing read action on an intermediate aggregate path");
    assert.deepEqual(missingHop.map(item => [item.severity, aggregatePath.getText(item.range)])
      .sort((left, right) => left[0] - right[0]), [
      [vscode.DiagnosticSeverity.Error, "links"],
      [vscode.DiagnosticSeverity.Warning, ":links"]
    ]);
    const relationshipLine = aggregatePath.getText().split("\n")
      .findIndex(line => line.includes("has_many :links,"));
    assert(relationshipLine >= 0);
    assert(await aggregatePathEditor.edit(edit =>
      edit.insert(aggregatePath.lineAt(relationshipLine).range.end, ", read_action: :selected")));
    await until(() => pathIssues().length === 0, "intermediate aggregate diagnostics to clear after selecting the read action");
    outcome.aggregateReadPathRanges = true;

    const aggregateJoin = await open("aggregate_join_action.spark");
    const aggregateJoinEditor = await vscode.window.showTextDocument(aggregateJoin);
    const joinIssues = () => vscode.languages.getDiagnostics(aggregateJoin.uri).filter(item =>
      item.message.includes("No read action exists for EditorSmoke.AggregateJoinLink"));
    const missingJoinRead = await until(() => {
      const items = joinIssues();
      return items.length === 2 && items;
    }, "read action required on the aggregate join resource");
    assert.deepEqual(missingJoinRead.map(item => [item.severity, aggregateJoin.getText(item.range)])
      .sort((left, right) => left[0] - right[0]), [
      [vscode.DiagnosticSeverity.Error, "tags"],
      [vscode.DiagnosticSeverity.Warning, ":tags"]
    ]);
    const joinLine = aggregateJoin.getText().split("\n")
      .findIndex(line => line.includes("has_many :tag_links,"));
    assert(joinLine >= 0);
    assert(await aggregateJoinEditor.edit(edit =>
      edit.insert(aggregateJoin.lineAt(joinLine).range.end, ", read_action: :selected")));
    const argumentIssues = () => vscode.languages.getDiagnostics(aggregateJoin.uri).filter(item =>
      item.message.includes("Read action :selected on EditorSmoke.AggregateJoinLink requires arguments [:minimum]"));
    const missingJoinArgument = await until(() => {
      const items = argumentIssues();
      return items.length === 2 && items;
    }, "required argument on the aggregate join action");
    assert.deepEqual(missingJoinArgument.map(item => [item.severity, aggregateJoin.getText(item.range)])
      .sort((left, right) => left[0] - right[0]), [
      [vscode.DiagnosticSeverity.Error, "tags"],
      [vscode.DiagnosticSeverity.Warning, ":tags"]
    ]);
    assert.equal(joinIssues().length, 0);
    assert(await aggregateJoinEditor.edit(edit =>
      edit.insert(aggregateJoin.lineAt(joinLine).range.end, ", read_action_arguments: %{minimum: 1}")));
    await until(() => argumentIssues().length === 0, "join aggregate diagnostics to clear after supplying the argument");
    outcome.aggregateJoinReadRanges = true;
    outcome.aggregateJoinArguments = true;

    const countLine = aggregateJoin.getText().split("\n")
      .findIndex(line => line.includes("count(tags)"));
    assert(countLine >= 0);
    const countText = aggregateJoin.lineAt(countLine).text;
    const targetEnd = new vscode.Position(countLine, countText.indexOf("tags)") + "tags".length);
    assert(await aggregateJoinEditor.edit(edit => edit.insert(targetEnd, ", read_action: :limited")));
    const terminalIssues = () => vscode.languages.getDiagnostics(aggregateJoin.uri).filter(item =>
      item.message.includes("Read action :limited on EditorSmoke.AggregateJoinTag requires arguments [:minimum_tag]"));
    const terminalIssue = await until(() => terminalIssues()[0], "missing argument on the inline aggregate's terminal action");
    assert.equal(terminalIssue.severity, vscode.DiagnosticSeverity.Error);
    assert.equal(aggregateJoin.getText(terminalIssue.range), ":limited");
    assert(await aggregateJoinEditor.edit(edit => edit.replace(terminalIssue.range, ":read")));
    await until(() => terminalIssues().length === 0, "inline aggregate terminal error to clear after changing the action");
    outcome.aggregateTerminalArguments = true;

    const highlight = await vscode.window.showTextDocument(await open("highlight.spark"), {preview: false});
    highlight.revealRange(new vscode.Range(0, 0, 0, 0));
    await vscode.commands.executeCommand("workbench.action.focusActiveEditorGroup");
    await fs.writeFile(probe.result, JSON.stringify(outcome));
    await until(() => fs.stat(probe.release).catch(() => false), "renderer test");
  } catch (error) {
    await fs.writeFile(probe.result, JSON.stringify({...outcome, error: error.stack}));
    throw error;
  }
};
