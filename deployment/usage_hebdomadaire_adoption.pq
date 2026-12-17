let
    Cles = {"Semaine", "TenantEntra", "ObjectId"},
    NormaliserDate = (valeur as any) as nullable date => Date.From(valeur, "fr-FR"),
    NormaliserId = (valeur as any) as nullable text =>
        if valeur = null then null else Text.Lower(Text.Trim(Text.From(valeur))),
    NormaliserComptes = (source as table) as table =>
        let
            Colonnes = Table.SelectColumns(source, Cles),
            Normalisees = Table.TransformColumns(Colonnes, {
                {"Semaine", NormaliserDate, type nullable date},
                {"TenantEntra", NormaliserId, type nullable text},
                {"ObjectId", NormaliserId, type nullable text}
            }),
            Completes = Table.SelectRows(Normalisees, each
                [Semaine] <> null and [TenantEntra] <> null and [TenantEntra] <> ""
                and [ObjectId] <> null and [ObjectId] <> "")
        in
            Table.Distinct(Completes),
    Habilites = NormaliserComptes(HabilitesHebdo),
    Actifs = NormaliserComptes(ActifsHebdo),
    HabilitesAvecActivite = Table.NestedJoin(Habilites, Cles, Actifs, Cles, "Activite", JoinKind.LeftOuter),
    AdoptionParSemaine = Table.Group(HabilitesAvecActivite, {"Semaine"}, {
        {"ComptesHabilites", each Table.RowCount(_), Int64.Type},
        {"ComptesCorrespondants", each List.Count(List.Select([Activite], each not Table.IsEmpty(_))), Int64.Type}
    }),
    Kpi = Table.TransformColumns(KPIHebdo, {
        {"Semaine", NormaliserDate, type nullable date},
        {"EvenementsObserves", each if _ = "" then null else Number.From(_), Int64.Type}
    }),
    AvecAdoption = Table.NestedJoin(Kpi, {"Semaine"}, AdoptionParSemaine, {"Semaine"}, "Adoption", JoinKind.LeftOuter),
    Effectifs = Table.ExpandTableColumn(AvecAdoption, "Adoption", {"ComptesHabilites", "ComptesCorrespondants"}),
    AvecActifs = Table.AddColumn(Effectifs, "ComptesHabilitesActifs", each
        if [EvenementsObserves] = null then null else [ComptesCorrespondants], Int64.Type),
    AvecTaux = Table.AddColumn(AvecActifs, "TauxUtilisationObservePct", each
        if [ComptesHabilites] = null or [ComptesHabilitesActifs] = null then null
        else Number.Round(100 * [ComptesHabilitesActifs] / [ComptesHabilites], 1, RoundingMode.AwayFromZero),
        type nullable number),
    Resultat = Table.RemoveColumns(AvecTaux, {"ComptesCorrespondants"})
in
    Table.Sort(Resultat, {{"Semaine", Order.Ascending}})
