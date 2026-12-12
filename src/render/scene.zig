//! The cell grid's paint order, the one copy `TerminalSurface` and the
//! pixel rigs both draw through.
//!
//! Backgrounds (CellPass rows, then GridPass overlay rows), cell-border
//! below-text strokes, text (both passes, with every overlay up to a
//! focused block cursor), cell-border above-text strokes, then the
//! remaining cursor shapes and the pane chrome. Images are not part of
//! it: they keep their own place around the grid.

const Atlas = @import("atlas.zig").Atlas;
const CellPass = @import("cell_pass.zig").CellPass;
const GridPass = @import("grid_pass.zig").GridPass;
const BorderPass = @import("border_pass.zig").BorderPass;
const Screen = @import("../grid/screen.zig").Screen;
const StylePool = @import("../grid/style_pool.zig").Pool;

/// Finish the cell build with the overlay before drawing either pass.
pub fn buildOverlay(cell: *CellPass, grid: *GridPass, screen: *Screen, pool: *const StylePool, atlas: *Atlas, focused: bool) !void {
    try grid.buildVertices(screen, pool, atlas, focused, cell.cells_rebuilt, cell.rebuilt_rows.items);
    // Either pass can evict a page after cells have baked its UVs, even
    // on the last frame before going idle. Repack both against the warmed
    // atlas once; never spin if the visible set exceeds atlas capacity.
    for (atlas.pages, cell.last_atlas_generations) |page, generation| {
        if (page.generation == generation) continue;
        try cell.rebuildAndUpload(screen, pool, atlas);
        try grid.buildVertices(screen, pool, atlas, focused, cell.cells_rebuilt, cell.rebuilt_rows.items);
        break;
    }
}

pub fn drawGrid(cell: *CellPass, grid: *GridPass, border: *BorderPass, atlas: *Atlas, viewport_w: i32, viewport_h: i32) void {
    cell.drawBackgrounds(atlas, viewport_w, viewport_h);
    grid.drawLayer(atlas, viewport_w, viewport_h, .backgrounds);
    border.draw(.below_text, viewport_w, viewport_h);
    cell.drawText(atlas, viewport_w, viewport_h);
    grid.drawLayer(atlas, viewport_w, viewport_h, .text);
    border.draw(.above_text, viewport_w, viewport_h);
    grid.drawLayer(atlas, viewport_w, viewport_h, .chrome);
}
