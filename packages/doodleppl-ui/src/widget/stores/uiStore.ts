import { defineStore } from 'pinia'
import { ref, watch } from 'vue'
import { nodeDefinitions, defaultEdgeStyles, type EdgeStyle } from '../config/nodeDefinitions'
import { storage } from '../utils/storage'

export type RightSidebarTab = 'properties' | 'run' | 'export'

/** A tab saved before Script, and then Code, folded into Run. */
export function migrateRightTab(stored: string | null): RightSidebarTab {
  if (stored === 'script' || stored === 'code') return 'run'
  if (stored === 'properties' || stored === 'run' || stored === 'export') return stored
  return 'properties'
}
export type LeftSidebarTab =
  | 'project'
  | 'palette'
  | 'data'
  | 'settings'
  | 'view'
  | 'connect'
  | 'help'
  | 'devtools'
export type GridStyle = 'dots' | 'lines'

export interface NodeStyle {
  backgroundColor: string
  borderColor: string
  borderWidth: number
  borderStyle: string
  backgroundOpacity: number
  shape: string
  width: number
  height: number
  labelFontSize: number
  labelColor: string
}

export const useUiStore = defineStore('ui', () => {
  const storagePrefix = ref('doodlebugs')

  const getStorageKey = (key: string) => `${storagePrefix.value}-${key}`

  // Initial State - Hydrate from localStorage immediately for the main app
  const activeRightTab = ref<RightSidebarTab>(
    migrateRightTab(storage.getItem(getStorageKey('activeRightTab')))
  )

  const isRightTabPinned = ref<boolean>(
    storage.getItem(getStorageKey('isRightTabPinned')) === 'true'
  )

  // Default to closed (false) only if not set or false in storage, but we check specific 'true' string
  const isRightSidebarOpen = ref<boolean>(
    storage.getItem(getStorageKey('isRightSidebarOpen')) === 'true'
  )

  const activeLeftTab = ref<LeftSidebarTab>(
    (storage.getItem(getStorageKey('activeLeftTab')) as LeftSidebarTab) || 'project'
  )

  const isLeftSidebarOpen = ref<boolean>(
    storage.getItem(getStorageKey('isLeftSidebarOpen')) === 'true'
  )

  const storedAccordion = storage.getItem(getStorageKey('activeLeftAccordionTabs'))
  const activeLeftAccordionTabs = ref<string[]>(
    storedAccordion ? JSON.parse(storedAccordion) : ['project']
  )

  const isGridEnabled = ref<boolean>(
    storage.getItem(getStorageKey('isGridEnabled')) !== 'false'
  )

  const gridSize = ref<number>(
    parseInt(storage.getItem(getStorageKey('gridSize')) || '30', 10)
  )

  const showZoomControls = ref<boolean>(
    storage.getItem(getStorageKey('showZoomControls')) !== 'false'
  )

  const showDebugPanel = ref<boolean>(
    storage.getItem(getStorageKey('showDebugPanel')) === 'true'
  )

  const showDetachModeControl = ref<boolean>(
    storage.getItem(getStorageKey('showDetachModeControl')) === 'true'
  )

  const isDetachModeActive = ref<boolean>(false)

  const canvasGridStyle = ref<GridStyle>(
    (storage.getItem(getStorageKey('canvasGridStyle')) as GridStyle) || 'dots'
  )

  const isDarkMode = ref<boolean>(storage.getItem(getStorageKey('darkMode')) === 'true')

  const isPaperStyle = ref<boolean>(storage.getItem(getStorageKey('paperStyle')) === 'true')

  // Node Styles
  const storedStyles = storage.getItem(getStorageKey('nodeStyles'))
  const initialNodeStyles: Record<string, NodeStyle> = {}

  nodeDefinitions.forEach((def) => {
    initialNodeStyles[def.nodeType] = { ...def.defaultStyle }
  })

  if (storedStyles) {
    try {
      const parsed = JSON.parse(storedStyles)
      Object.keys(initialNodeStyles).forEach((key) => {
        if (parsed[key]) {
          initialNodeStyles[key] = { ...initialNodeStyles[key], ...parsed[key] }
        }
      })
    } catch (e) {
      console.error(e)
    }
  }
  const nodeStyles = ref<Record<string, NodeStyle>>({ ...initialNodeStyles })

  // Edge Styles
  const storedEdgeStyles = storage.getItem(getStorageKey('edgeStyles'))
  let initialEdgeStylesVal = { ...defaultEdgeStyles }

  if (storedEdgeStyles) {
    try {
      initialEdgeStylesVal = { ...initialEdgeStylesVal, ...JSON.parse(storedEdgeStyles) }
    } catch (e) {
      console.error(e)
    }
  }
  const edgeStyles = ref<Record<'stochastic' | 'deterministic', EdgeStyle>>(initialEdgeStylesVal)

  // Function to initialize/reload store with new prefix (Used by Widget)
  const setPrefix = (prefix: string) => {
    storagePrefix.value = prefix

    // Re-hydrate state from new keys
    activeRightTab.value =
      migrateRightTab(storage.getItem(getStorageKey('activeRightTab')))
    isRightTabPinned.value = storage.getItem(getStorageKey('isRightTabPinned')) === 'true'
    isRightSidebarOpen.value = storage.getItem(getStorageKey('isRightSidebarOpen')) === 'true'
    activeLeftTab.value =
      (storage.getItem(getStorageKey('activeLeftTab')) as LeftSidebarTab) || 'project'
    isLeftSidebarOpen.value = storage.getItem(getStorageKey('isLeftSidebarOpen')) === 'true'

    const storedAccordion = storage.getItem(getStorageKey('activeLeftAccordionTabs'))
    activeLeftAccordionTabs.value = storedAccordion ? JSON.parse(storedAccordion) : ['project']

    isGridEnabled.value = storage.getItem(getStorageKey('isGridEnabled')) !== 'false'
    gridSize.value = parseInt(storage.getItem(getStorageKey('gridSize')) || '30', 10)
    showZoomControls.value = storage.getItem(getStorageKey('showZoomControls')) !== 'false'
    showDebugPanel.value = storage.getItem(getStorageKey('showDebugPanel')) === 'true'
    showDetachModeControl.value =
      storage.getItem(getStorageKey('showDetachModeControl')) === 'true'
    canvasGridStyle.value =
      (storage.getItem(getStorageKey('canvasGridStyle')) as GridStyle) || 'dots'
    isDarkMode.value = storage.getItem(getStorageKey('darkMode')) === 'true'
    isPaperStyle.value = storage.getItem(getStorageKey('paperStyle')) === 'true'

    // Styles
    const storedStyles = storage.getItem(getStorageKey('nodeStyles'))
    if (storedStyles) {
      try {
        const parsed = JSON.parse(storedStyles)
        Object.keys(initialNodeStyles).forEach((key) => {
          if (parsed[key]) {
            nodeStyles.value[key] = { ...initialNodeStyles[key], ...parsed[key] }
          }
        })
      } catch (e) {
        console.error(e)
      }
    } else {
      // Reset to defaults if nothing stored for this prefix
      Object.keys(initialNodeStyles).forEach((key) => {
        nodeStyles.value[key] = { ...initialNodeStyles[key] }
      })
    }

    const storedEdgeStyles = storage.getItem(getStorageKey('edgeStyles'))
    if (storedEdgeStyles) {
      try {
        edgeStyles.value = { ...defaultEdgeStyles, ...JSON.parse(storedEdgeStyles) }
      } catch (e) {
        console.error(e)
      }
    } else {
      edgeStyles.value = { ...defaultEdgeStyles }
    }
  }

  // Watchers for Persistence
  watch(activeRightTab, (newTab) => storage.setItem(getStorageKey('activeRightTab'), newTab))
  watch(isRightTabPinned, (isPinned) =>
    storage.setItem(getStorageKey('isRightTabPinned'), isPinned.toString())
  )
  watch(isRightSidebarOpen, (isOpen) =>
    storage.setItem(getStorageKey('isRightSidebarOpen'), isOpen.toString())
  )
  watch(activeLeftTab, (newTab) => storage.setItem(getStorageKey('activeLeftTab'), newTab))
  watch(isLeftSidebarOpen, (isOpen) =>
    storage.setItem(getStorageKey('isLeftSidebarOpen'), isOpen.toString())
  )
  watch(
    activeLeftAccordionTabs,
    (tabs) => storage.setItem(getStorageKey('activeLeftAccordionTabs'), JSON.stringify(tabs)),
    { deep: true }
  )
  watch(isGridEnabled, (val) => storage.setItem(getStorageKey('isGridEnabled'), String(val)))
  watch(gridSize, (val) => storage.setItem(getStorageKey('gridSize'), String(val)))
  watch(showZoomControls, (val) =>
    storage.setItem(getStorageKey('showZoomControls'), String(val))
  )
  watch(showDebugPanel, (val) => storage.setItem(getStorageKey('showDebugPanel'), String(val)))
  watch(showDetachModeControl, (val) =>
    storage.setItem(getStorageKey('showDetachModeControl'), String(val))
  )
  watch(canvasGridStyle, (style) => storage.setItem(getStorageKey('canvasGridStyle'), style))
  watch(isDarkMode, (val) => storage.setItem(getStorageKey('darkMode'), String(val)))
  watch(isPaperStyle, (val) => storage.setItem(getStorageKey('paperStyle'), String(val)))
  watch(
    nodeStyles,
    (styles) => storage.setItem(getStorageKey('nodeStyles'), JSON.stringify(styles)),
    { deep: true }
  )
  watch(
    edgeStyles,
    (styles) => storage.setItem(getStorageKey('edgeStyles'), JSON.stringify(styles)),
    { deep: true }
  )

  // Actions
  const setActiveRightTab = (tab: RightSidebarTab) => {
    activeRightTab.value = tab
    if (!isRightSidebarOpen.value) {
      isRightSidebarOpen.value = true
    }
  }

  const toggleRightTabPinned = () => {
    isRightTabPinned.value = !isRightTabPinned.value
  }

  const toggleRightSidebar = () => {
    isRightSidebarOpen.value = !isRightSidebarOpen.value
  }

  const handleLeftTabClick = (tab: LeftSidebarTab) => {
    if (activeLeftTab.value === tab && isLeftSidebarOpen.value) {
      isLeftSidebarOpen.value = false
    } else {
      isLeftSidebarOpen.value = true
      activeLeftTab.value = tab
    }
  }

  const toggleLeftSidebar = () => {
    isLeftSidebarOpen.value = !isLeftSidebarOpen.value
  }

  const toggleDarkMode = () => {
    isDarkMode.value = !isDarkMode.value
  }

  const toggleDetachMode = () => {
    isDetachModeActive.value = !isDetachModeActive.value
  }

  return {
    setPrefix,
    activeRightTab,
    isRightTabPinned,
    isRightSidebarOpen,
    setActiveRightTab,
    toggleRightTabPinned,
    toggleRightSidebar,
    activeLeftTab,
    isLeftSidebarOpen,
    handleLeftTabClick,
    toggleLeftSidebar,
    activeLeftAccordionTabs,
    canvasGridStyle,
    isDarkMode,
    toggleDarkMode,
    isPaperStyle,
    nodeStyles,
    edgeStyles,
    isGridEnabled,
    gridSize,
    showZoomControls,
    showDebugPanel,
    showDetachModeControl,
    isDetachModeActive,
    toggleDetachMode,
  }
})
