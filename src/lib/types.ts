export type UnitKind = 'pak' | 'ue4sscore' | 'ue4ss' | 'asi' | 'dll';
export type ModState = 'on' | 'off' | 'partial' | 'missing';

export interface GameLayout {
  root: string;
  paksRel: string;
  modsRel: string;
  notmodsRel: string;
  logicRel: string;
  binRel: string;
  platform: string;
  exe: string;
  isGamePass: boolean;
  writable: boolean;
}

export interface Profile {
  Name: string;
  On: string[];
}

export interface AreaStat {
  name: string;
  count: number;
  category: string;
}

export interface ConflictEntry {
  otherId: string;
  otherName: string;
  files: string[];
  active: boolean;
  winner: 'self' | 'other' | 'mixed';
}

export interface DiskFileView {
  diskRel: string;
  rel: string;
  disabled: boolean;
  size: number;
  unitKey: string;
  kind: UnitKind;
}

export interface ModView {
  id: string;
  name: string;
  nameAuto: boolean;
  description: string;
  category: string;
  categoryAuto: boolean;
  resolvedCategory: string;
  version: string;
  url: string;
  notes: string;
  source: string;
  added: string;
  updated: string;
  state: ModState;
  size: number;
  loadPos: number;
  unitCount: number;
  kinds: UnitKind[];
  warnings: string[];
  areaSummary: string;
  areas: AreaStat[];
  internalFiles: string[];
  internalFileCount: number;
  diskFiles: DiskFileView[];
  folders: string[];
  conflicts: ConflictEntry[];
  activeConflicts: number;
  isLosingConflict: boolean;
  isWinningConflict: boolean;
  hasPak: boolean;
  canSplit: boolean;
  statusHint: string;
  mtimeTs: number;
}

export interface MergeSuggestion {
  signature: string;
  suggestedName: string;
  modIds: string[];
  modNames: string[];
}

export interface ImportVariantOption {
  id: string;
  label: string;
  fileCount: number;
}

export interface ImportVariantGroup {
  id: string;
  label: string;
  options: ImportVariantOption[];
  defaultOptionId: string;
}

export interface ImportConflict {
  modId: string;
  modName: string;
  active: boolean;
  commonFiles: string[];
}

export interface ImportPreview {
  sourcePath: string;
  archiveName: string;
  suggestedName: string;
  version: string;
  url: string;
  readme: string;
  fileCount: number;
  hasUe4ssMods: boolean;
  hasUe4ssCore: boolean;
  targetSummary: string[];
  conflicts: ImportConflict[];
  variants: ImportVariantGroup[];
  existingModId: string | null;
  existingModName: string | null;
  similarName: boolean;
}

export type ThemeName = 'rust' | 'zone' | 'pda' | 'github-dark';

export interface AppSnapshot {
  game: GameLayout | null;
  gameRunning: boolean;
  lang: 'ru' | 'en';
  sort: string;
  installFolder: string;
  theme: ThemeName;
  showHints: boolean;
  mods: ModView[];
  profiles: Profile[];
  mergeSuggestions: MergeSuggestion[];
  categories: string[];
  totalCount: number;
  enabledCount: number;
  conflictCount: number;
  totalSize: number;
  appVersion: string;
  dataDir: string;
}

export interface ImportResult {
  installedIds: string[];
  skipped: boolean;
  message: string;
  fileCount: number;
}
