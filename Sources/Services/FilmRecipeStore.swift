import Foundation

/// Persists personal film & layout recipes in `UserDefaults`, seeding two curated defaults
/// (`东京夜景` and `日系画廊`) on first launch while allowing full user customization and deletion.
@MainActor
final class FilmRecipeStore: ObservableObject {
    @Published private(set) var recipes: [FilmRecipe] = []

    private static let recipesKey = "com.trishot.filmRecipes.v1"
    private static let seededKey = "com.trishot.filmRecipesSeeded.v1"

    init() {
        load()
    }

    private func load() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.recipesKey),
           let decoded = try? JSONDecoder().decode([FilmRecipe].self, from: data) {
            recipes = decoded
            return
        }

        if !defaults.bool(forKey: Self.seededKey) {
            recipes = Self.defaultCuratedRecipes()
            defaults.set(true, forKey: Self.seededKey)
            persist()
        } else {
            recipes = []
        }
    }

    @discardableResult
    func saveCurrentSettings(named rawName: String, from settings: TriShotRenderSettings) -> FilmRecipe? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let safeName = String(trimmed.prefix(18))

        let recipe = FilmRecipe(
            name: safeName,
            filmPreset: settings.filmPreset,
            customLUTID: settings.customLUT?.id,
            customLUTName: settings.customLUT?.name,
            filterIntensity: settings.filterIntensity,
            frameStyle: settings.frameStyle,
            layoutMode: settings.layoutMode,
            blackMistStrength: settings.blackMistStrength,
            lightLeakEnabled: settings.lightLeakEnabled,
            dateStampEnabled: settings.dateStampEnabled,
            focalStampEnabled: settings.focalStampEnabled,
            cityStampEnabled: settings.cityStampEnabled,
            reversedSlotOrder: settings.reversedSlotOrder
        )

        // Replace existing recipe with identical name if user overwrites it, otherwise prepend
        if let existingIdx = recipes.firstIndex(where: { $0.name == safeName }) {
            recipes[existingIdx] = recipe
        } else {
            recipes.insert(recipe, at: 0)
        }
        persist()
        return recipe
    }

    func delete(_ recipe: FilmRecipe) {
        recipes.removeAll { $0.id == recipe.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(recipes) {
            UserDefaults.standard.set(data, forKey: Self.recipesKey)
        }
    }

    private static func defaultCuratedRecipes() -> [FilmRecipe] {
        [
            FilmRecipe(
                name: "东京夜景",
                filmPreset: .cinestill800T,
                filterIntensity: 0.85,
                frameStyle: .cinemaWide,
                layoutMode: .verticalTri,
                blackMistStrength: 0.45,
                lightLeakEnabled: false,
                dateStampEnabled: true,
                focalStampEnabled: true,
                cityStampEnabled: true,
                reversedSlotOrder: false
            ),
            FilmRecipe(
                name: "日系画廊",
                filmPreset: .superia,
                filterIntensity: 0.90,
                frameStyle: .galleryWhite,
                layoutMode: .verticalTri,
                blackMistStrength: 0.0,
                lightLeakEnabled: false,
                dateStampEnabled: false,
                focalStampEnabled: true,
                cityStampEnabled: true,
                reversedSlotOrder: false
            )
        ]
    }
}
