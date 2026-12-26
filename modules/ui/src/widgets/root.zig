//! Tier-1 shared widget library facade.

pub const basic = @import("basic.zig");
pub const buttons = @import("buttons.zig");
pub const numeric = @import("numeric.zig");
pub const text_select = @import("text_select.zig");
pub const containers = @import("containers.zig");
pub const visualization = @import("visualization.zig");

pub const label = basic.label;
pub const LabelVariant = basic.LabelVariant;
pub const LabelOptions = basic.LabelOptions;
pub const badge = basic.badge;
pub const separator = basic.separator;
pub const image = basic.image;
pub const viewportImage = basic.viewportImage;
pub const progressBar = basic.progressBar;
pub const spinner = basic.spinner;
pub const tooltip = basic.tooltip;

pub const button = buttons.button;
pub const ButtonOptions = buttons.ButtonOptions;
pub const iconButton = buttons.iconButton;
pub const iconButtonStyled = buttons.iconButtonStyled;
pub const toggleButton = buttons.toggleButton;
pub const checkbox = buttons.checkbox;
pub const radioGroup = buttons.radioGroup;
pub const segmentedControl = buttons.segmentedControl;

pub const sliderFloat = numeric.sliderFloat;
pub const sliderInt = numeric.sliderInt;
pub const dragFloat = numeric.dragFloat;
pub const dragInt = numeric.dragInt;
pub const vec2Input = numeric.vec2Input;
pub const vec3Input = numeric.vec3Input;
pub const vec4Input = numeric.vec4Input;
pub const colorSwatch = numeric.colorSwatch;
pub const colorPicker = numeric.colorPicker;
pub const rgbToHsv = numeric.rgbToHsv;
pub const hsvToRgb = numeric.hsvToRgb;

pub const textInput = text_select.textInput;
pub const textInputEx = text_select.textInputEx;
pub const TextInputOptions = text_select.TextInputOptions;
pub const TextInputResult = text_select.TextInputResult;
pub const searchBox = text_select.searchBox;
pub const searchBoxWithAllocator = text_select.searchBoxWithAllocator;
pub const dropdown = text_select.dropdown;
pub const dropdownWithWidth = text_select.dropdownWithWidth;
pub const beginMenuBar = text_select.beginMenuBar;
pub const endMenuBar = text_select.endMenuBar;
pub const beginPopupMenu = text_select.beginPopupMenu;
pub const endPopupMenu = text_select.endPopupMenu;
pub const menuItem = text_select.menuItem;
pub const beginContextMenu = text_select.beginContextMenu;
pub const endContextMenu = text_select.endContextMenu;

pub const beginScrollArea = containers.beginScrollArea;
pub const endScrollArea = containers.endScrollArea;
pub const VirtualWindow = containers.VirtualWindow;
pub const beginVirtualList = containers.beginVirtualList;
pub const endVirtualList = containers.endVirtualList;
pub const collapsingHeader = containers.collapsingHeader;
pub const treeNode = containers.treeNode;
pub const tabBar = containers.tabBar;
pub const splitter = containers.splitter;
pub const TableState = containers.TableState;
pub const tableHeader = containers.tableHeader;
pub const beginModal = containers.beginModal;
pub const endModal = containers.endModal;

pub const plotLines = visualization.plotLines;
pub const histogram = visualization.histogram;
pub const BezierCurveState = visualization.BezierCurveState;
pub const curveEditor = visualization.curveEditor;
pub const GradientStop = visualization.GradientStop;
pub const gradientEditor = visualization.gradientEditor;
