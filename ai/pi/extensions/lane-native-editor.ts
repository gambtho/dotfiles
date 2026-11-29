import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import {
  createBashToolDefinition,
  createLocalBashOperations,
} from "@earendil-works/pi-coding-agent";

import { installLaneNativeEditor } from "./lane-native-editor-core.ts";

export { isLaneSession } from "./lane-native-editor-core.ts";

export default function installLaneNativeEditorExtension(pi: ExtensionAPI): void {
  installLaneNativeEditor(pi, createBashToolDefinition, createLocalBashOperations);
}
