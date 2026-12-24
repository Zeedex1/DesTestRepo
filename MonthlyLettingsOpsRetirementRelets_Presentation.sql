USE [Presentation];
GO
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
-- Preserve the report schema in the new Presentation database.
-- Requires CREATE SCHEMA permission only if the rpt schema does not yet exist.
IF SCHEMA_ID(N'rpt') IS NULL
    EXEC(N'CREATE SCHEMA [rpt] AUTHORIZATION [dbo];');
GO

/*
  Optimized report-only rebuild for the new database architecture.
  Deploy: Presentation.rpt.MonthlyLettingsOpsRetirementRelets_Optimized.
  Every permanent source relation (including calendar, report dimensions,
  history and optional baseline) is read from Landing.dbo. No table data
  is written to either database. If a source uses a different schema, update
  both its qualified reference and the dependency inventory below.
  SQL Server 2016 SP1+; the executing principal requires permission to read
  Landing and execute the procedure in Presentation.
  49 report columns, original report join semantics/filters and date windows retained.
  Null-rejecting outer joins are rewritten to INNER JOIN; other join multiplicity is preserved.
  CHECK = input object inventory; REPORT = original populated warehouse rent totals;
  REBUILD = compute only report accounts, current-year account/week eligibility,
            and Gross_Rent; retain historical Inter6 rows as before.

  The final report uses only Account_Ref and Gross_Rent from transaction detail.
  Remove unused debit-element, void-debit-element, monthly/quarterly debit,
  net rent, benefit amounts, annual debit, weekly-equivalent and balance value
  calculations. Preserve row eligibility and non-unique join cardinalities.
  HB history is read ONLY when multiple RAC_ACCNOs per report Account_Ref can
  multiply gross rows in the original HB join. A reduced existence query retains
  that behavior, rather than silently assuming the accounts mapping is unique.

  Existing source tables only (no permanent views, no data modifications).
  Historical Inter6 records are read. The static pre-2003 calendar is not needed
  for the current-year (>=2007) activity rebuild; this assumes that table
  contains only pre-2003 calendar records as described. No calendar is recreated.
  Landing source account keys and strings must have compatible collations.
  The source-key collation is inherited for temporary activity rows.
  Report account keys must be compatible with the XML varchar(25) destination
  and historical account key type, without lossy conversion. Monetary sums
  assume exact numeric data types; changes in aggregation order can affect
  floating-point rounding/overflow. Validate output and execution plans on SQL Server.
  This optimized report does NOT rebuild every SSIS output or reproduce the unused
  wide account-detail columns. Compare with the original procedure before rollout.
*/
CREATE OR ALTER PROCEDURE [rpt].[MonthlyLettingsOpsRetirementRelets_Optimized]
    @StartDate date,
    @EndDate date,
    @RunMode varchar(10) = 'REBUILD',
    @AsOfDate date = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @StartDate IS NULL OR @EndDate IS NULL OR @StartDate > @EndDate
        THROW 51100, 'Supply a valid start date and end date.', 1;
    SET @RunMode = UPPER(LTRIM(RTRIM(@RunMode)));
    IF @RunMode IS NULL OR @RunMode NOT IN ('CHECK','REPORT','REBUILD')
        THROW 51101, 'RunMode must be CHECK, REPORT or REBUILD.', 1;
    SET @AsOfDate = COALESCE(@AsOfDate, CONVERT(date, GETDATE()));
    DECLARE @StartOfLastMonth datetime = DATEADD(day, 2, EOMONTH(@AsOfDate, -2));
    DECLARE @EndOfLastMonth datetime = DATEADD(second, -1,
        DATEADD(day, 1, CONVERT(datetime, EOMONTH(@AsOfDate, -1))));

    -- Required source inventory. No intermediate views or tables are required.
    CREATE TABLE #LandingRequiredObjects (
        ScopeName varchar(12) NOT NULL,
        DbName sysname NOT NULL,
        SchemaName sysname NOT NULL,
        ObjectName sysname NOT NULL,
        ObjectKind varchar(25) NOT NULL DEFAULT 'MISSING / NOT VISIBLE'
    );
    INSERT INTO #LandingRequiredObjects (ScopeName, DbName, SchemaName, ObjectName)
    VALUES
    (N'REPORT', N'Landing', N'dbo', N'Account_Debit_OTHERCHARG'),
    (N'REPORT', N'Landing', N'dbo', N'Account_Debit_RENTCHARGE'),
    (N'REPORT', N'Landing', N'dbo', N'Account_Debit_SERVICECHG'),
    (N'REPORT', N'Landing', N'dbo', N'Account_Unit_Plus'),
    (N'REPORT', N'Landing', N'dbo', N'Accounts_Plus'),
    (N'REPORT', N'Landing', N'dbo', N'Admin_Allocations'),
    (N'REPORT', N'Landing', N'dbo', N'Admin_Allocations_ALA'),
    (N'REPORT', N'Landing', N'dbo', N'Admin_Estate_Mgt'),
    (N'REPORT', N'Landing', N'dbo', N'Admin_Geography_Prop'),
    (N'REPORT', N'Landing', N'dbo', N'Admin_Income_Recovery'),
    (N'REPORT', N'Landing', N'dbo', N'Admin_Repairs_Unit'),
    (N'REPORT', N'Landing', N'dbo', N'Occupancy'),
    (N'REPORT', N'Landing', N'dbo', N'Prop_Addresses'),
    (N'REPORT', N'Landing', N'dbo', N'Prop_Elements_All'),
    (N'REPORT', N'Landing', N'dbo', N'Property'),
    (N'REPORT', N'Landing', N'dbo', N'RPT_People_Tenancy_Current'),
    (N'REPORT', N'Landing', N'dbo', N'Tenancy'),
    (N'REPORT', N'Landing', N'dbo', N'Tenancy_Previous_Void'),
    (N'REPORT', N'Landing', N'dbo', N'Void_Instance_Detail'),
    (N'REPORT', N'Landing', N'dbo', N'Void_Instance_Event_Dates'),
    (N'REBUILD', N'Landing', N'dbo', N'TRANSACTIONS'),
    (N'REBUILD', N'Landing', N'dbo', N'SUMMARY_TRANSACTIONS'),
    (N'REBUILD', N'Landing', N'dbo', N'DEBIT_DETAILS'),
    (N'REBUILD', N'Landing', N'dbo', N'Accounts'),
    (N'REBUILD', N'Landing', N'dbo', N'Lookup_Trans_Type_Group'),
    (N'REBUILD', N'Landing', N'dbo', N'VOID_DEBIT_DETAILS'),
    (N'REBUILD', N'Landing', N'dbo', N'VOID_TRANSACTIONS'),
    (N'REBUILD', N'Landing', N'dbo', N'ACCOUNT_BALANCES'),
    (N'REBUILD', N'Landing', N'dbo', N'ADMIN_PERIODS'),
    (N'REBUILD', N'Landing', N'dbo', N'SUMMARY_RENTS'),
    (N'CONDITIONAL', N'Landing', N'dbo', N'HB_HISTORY'),
    (N'REBUILD', N'Landing', N'dbo', N'Transactions_Recent_Inter6_New'),
    (N'REBUILD', N'Landing', N'dbo', N'Time_Fin_Calendar'),
    (N'BASELINE', N'Landing', N'dbo', N'Transactions_Recent_Account_Detail');

    UPDATE o
    SET ObjectKind = CASE
        WHEN OBJECT_ID(n.QName, N'U') IS NOT NULL THEN 'TABLE'
        WHEN OBJECT_ID(n.QName, N'V') IS NOT NULL THEN 'VIEW - NOT INLINED'
        WHEN OBJECT_ID(n.QName, N'FN') IS NOT NULL OR OBJECT_ID(n.QName, N'FS') IS NOT NULL THEN 'SCALAR FUNCTION'
        WHEN OBJECT_ID(n.QName) IS NOT NULL THEN 'OTHER'
        ELSE 'MISSING / NOT VISIBLE'
    END
    FROM #LandingRequiredObjects o
    CROSS APPLY (VALUES (QUOTENAME(o.DbName)+N'.'+QUOTENAME(o.SchemaName)+N'.'+QUOTENAME(o.ObjectName))) n(QName);

    IF @RunMode = 'CHECK'
    BEGIN
        -- One list: the actual dependencies and whether they are ready.
        -- BASELINE applies only to the optional REPORT execution mode.
        SELECT ScopeName, DbName, SchemaName, ObjectName, ObjectKind,
               CASE WHEN ScopeName='CONDITIONAL' THEN 'REQUIRED ONLY FOR MULTI-RAC ACCOUNTS'
                    WHEN ScopeName='FUNCTION' AND ObjectKind='SCALAR FUNCTION' THEN 'READY'
                    WHEN ScopeName<>'FUNCTION' AND ObjectKind='TABLE' THEN 'READY'
                    WHEN ObjectKind='VIEW - NOT INLINED' THEN 'SUPPLY VIEW DEFINITION'
                    ELSE 'CHECK NAME / DATABASE / TYPE / PERMISSIONS' END AS Status
        FROM #LandingRequiredObjects ORDER BY ScopeName, ObjectName;

        -- Check the actual source database (not Presentation). A temp inventory
        -- is visible inside this metadata-only dynamic batch, so all source
        -- view definitions can be located without maintaining a second list.
        IF DB_ID(N'Landing') IS NOT NULL AND HAS_DBACCESS(N'Landing')=1
        BEGIN
            EXEC sys.sp_executesql N'
                USE [Landing];
                SELECT N''Landing'' AS DatabaseName, sc.name AS SchemaName,
                       v.name AS ObjectName, m.definition AS SQLDefinition
                FROM [Landing].sys.views v
                INNER JOIN [Landing].sys.schemas sc ON sc.schema_id=v.schema_id
                LEFT JOIN [Landing].sys.sql_modules m ON m.object_id=v.object_id
                WHERE EXISTS (SELECT 1 FROM #LandingRequiredObjects o
                              WHERE o.DbName=N''Landing''
                                AND o.SchemaName COLLATE DATABASE_DEFAULT=sc.name
                                AND o.ObjectName COLLATE DATABASE_DEFAULT=v.name)
                ORDER BY sc.name,v.name;';
        END;
        RETURN;
    END;

    IF DB_ID(N'Landing') IS NULL OR COALESCE(HAS_DBACCESS(N'Landing'),0)<>1
        THROW 51107, 'Landing database is unavailable or not accessible to this caller.', 1;

    -- Fail before executing any report/rebuild query when required input tables
    -- are absent or are views that have not yet been inlined.
    IF EXISTS (
        SELECT 1 FROM #LandingRequiredObjects
        WHERE (ScopeName='REPORT'
           OR (@RunMode='REPORT' AND ScopeName='BASELINE')
           OR (@RunMode='REBUILD' AND ScopeName IN ('REBUILD','FUNCTION')))
          AND ((ScopeName='FUNCTION' AND ObjectKind<>'SCALAR FUNCTION')
               OR (ScopeName<>'FUNCTION' AND ObjectKind<>'TABLE'))
    )
    BEGIN
        SELECT ScopeName, DbName, SchemaName, ObjectName, ObjectKind
        FROM #LandingRequiredObjects
        WHERE (ScopeName='REPORT'
           OR (@RunMode='REPORT' AND ScopeName='BASELINE')
           OR (@RunMode='REBUILD' AND ScopeName IN ('REBUILD','FUNCTION')))
          AND ((ScopeName='FUNCTION' AND ObjectKind<>'SCALAR FUNCTION')
               OR (ScopeName<>'FUNCTION' AND ObjectKind<>'TABLE'))
        ORDER BY ScopeName, ObjectName;
        THROW 51103, 'Required Landing sources are missing or not physical tables. Run CHECK for details.', 1;
    END;

    DECLARE @Stage nvarchar(200) = N'Report descriptors';
    BEGIN TRY
        ;WITH ReportVoidEvents AS (
            SELECT
                        P.Prop_Ref
                        ,VID.Void_End_Date
                        ,VID.VIN_REFNO
                        ,VIED.Keys_to_Lettings_Team_KEYL_Event_Date
                        ,VIED.Keys_Received_KEYR_Event_Date
                        ,VID.Void_Start_Date
                    FROM [Landing].[dbo].[Void_Instance_Event_Dates] VIED
                        INNER JOIN [Landing].[dbo].[Void_Instance_Detail] VID ON VIED.VIN_REFNO = VID.VIN_REFNO
                        INNER JOIN [Landing].[dbo].[Accounts_Plus] AP ON VID.VIN_REFNO = AP.VIN_REFNO
                        INNER JOIN [Landing].[dbo].[Account_Unit_Plus] AUP ON AP.Acc_Unit = AUP.Acc_Unit
                        LEFT OUTER JOIN [Landing].[dbo].[Property] P ON AUP.Acc_Unit = P.Prop_Ref
                    WHERE VID.Void_End_Date BETWEEN @StartOfLastMonth AND @EndOfLastMonth
        )
        SELECT T.TCY_REFNO AS TenancyRef
            ,AEM.BSA_Desc AS EMBusinessSubAreaDesc
            ,AEM.SUB_Desc AS EMSubDesc
            ,T.TCY_CREATED_BY AS TenancyCreatedBy
            ,T.TCY_ACT_START_DATE AS TenancyStartDate
            ,T.TEN_SRCE_Desc AS TenancySourceDesc
            ,P.Prop_Type_Desc AS PropertyTypeDesc
            ,PEA.BEDS_Desc_Short AS BedsDescShort
            ,UPPER(AGP.LA_Desc) AS LocalAuthorityDesc
            ,AAA.APC_Desc AS ALAPatchDesc
            ,@StartOfLastMonth AS StartOfLastMonth
            ,VID.VREASON_Code AS VoidReasonCode
            ,VID.VREASON_Desc AS VoidReasonDesc
            ,@EndOfLastMonth AS EndOfLastMonth
            ,AA.APC_Desc AS ALPatchDesc
            ,T.TCY_CREATED_DATE AS TenancyCreatedDate
            ,AEM.BA_Desc AS EMBusinessAreaDesc
            ,RPTC.Person_Ref AS PersonRef
            ,AIR.IPC_Desc AS IRPatchDesc
            ,RPTC.TENURE_Desc AS TenureDesc
            ,ADR.Total_RENTCHARGE AS TotalRentCharge
            ,P.Prop_Ref AS PropertyRef
            ,ADS.Total_SERVICECHG AS TotalServiceCharge
            ,ADS.Total_SERVICECHG_Wkly_Eqv AS TotalServiceChargeWklyEqv
            ,ADR.Total_RENTCHARGE_Wkly_Eqv AS TotalRentChargeWklyEqv
            ,ADO.Total_OTHERCHARG AS TotalOtherCharge
            ,ADO.Total_OTHERCHARG_Wkly_Eqv AS TotalOtherChargeWklyEqv
            ,T.TCY_TTY_CODE AS TenancyTypeCode
            ,AP.Account_Ref AS SourceAccountRef
            ,RU.CON_Code AS RPContractorCode
            ,RU.CON_Desc AS RPContractorDesc
            ,T.TTY_DESCRIPTION AS TenancyTypeDescription
            ,ADR.BASICRENT AS BasicRent
            ,ADR.FAIRRENT AS FairRent
            ,ADR.REGRENT AS RegRent
            ,PEA.NEWREGRENT AS NewRegRent
            ,PEA.NROSHTR AS Nroshtr
            ,PEA.RELETRENT AS Reletrent
            ,O.Prev_TCY_REFNO AS PreviousTenancyRefNo
            ,TPV.Prev_Void_Start AS PreviousVoidStartDate
            ,AEM.HTL_Desc AS EMTeamLeaderDesc
            ,AEM.HTL_Code AS EMTeamLeaderCode
            ,DATEDIFF(DAY, TPV.Prev_Void_Start, T.TCY_ACT_START_DATE) AS DaysTurnaround
            ,VOID.VIN_REFNO AS VoidInstanceRef
            ,VOID.Keys_Received_KEYR_Event_Date AS KeysReceivedKeyrEventDate
            ,VOID.Keys_to_Lettings_Team_KEYL_Event_Date AS KeysToLettingsTeamKeylEventDate
            ,VOID.Void_Start_Date AS VoidOccupancyStartDate
            ,VOID.Void_End_Date AS VoidOccupancyEndDate
            ,DATEDIFF(DAY, VOID.Keys_to_Lettings_Team_KEYL_Event_Date, T.TCY_ACT_START_DATE) AS DaysReadyToLet
        INTO #ReportRows
        FROM [Landing].[dbo].[Accounts_Plus] AP
            LEFT OUTER JOIN [Landing].[dbo].[Occupancy] O ON AP.Occ_Ref = O.Occ_Ref
            LEFT OUTER JOIN [Landing].[dbo].[Void_Instance_Detail] VID ON AP.VIN_REFNO = VID.VIN_REFNO
            INNER JOIN [Landing].[dbo].[Tenancy] T ON AP.Tenancy_Ref = T.TCY_REFNO
            INNER JOIN [Landing].[dbo].[RPT_People_Tenancy_Current] RPTC ON T.TCY_REFNO = RPTC.TCY_REFNO
            LEFT OUTER JOIN [Landing].[dbo].[Tenancy_Previous_Void] TPV ON T.TCY_REFNO = TPV.TCY_REFNO
            LEFT OUTER JOIN [Landing].[dbo].[Account_Debit_OTHERCHARG] ADO ON AP.Account_Ref = ADO.Account_Ref
            LEFT OUTER JOIN [Landing].[dbo].[Account_Debit_RENTCHARGE] ADR ON AP.Account_Ref = ADR.Account_Ref
            LEFT OUTER JOIN [Landing].[dbo].[Account_Debit_SERVICECHG] ADS ON AP.Account_Ref = ADS.Account_Ref
            INNER JOIN [Landing].[dbo].[Account_Unit_Plus] AUP ON AP.Acc_Unit = AUP.Acc_Unit
            INNER JOIN [Landing].[dbo].[Admin_Repairs_Unit] RU ON AUP.Acc_Unit = RU.Unit_Code
            INNER JOIN [Landing].[dbo].[Admin_Income_Recovery] AIR ON AUP.SCH_Code = AIR.SCH_Code
            INNER JOIN [Landing].[dbo].[Admin_Estate_Mgt] AEM ON AUP.SCH_Code = AEM.SCH_Code
            LEFT OUTER JOIN [Landing].[dbo].[Admin_Geography_Prop] AGP ON AUP.Acc_Unit = AGP.Prop_Ref
            LEFT OUTER JOIN [Landing].[dbo].[Property] P ON AUP.Acc_Unit = P.Prop_Ref
            LEFT OUTER JOIN [Landing].[dbo].[Prop_Elements_All] PEA ON AUP.Acc_Unit = PEA.Prop_Ref
            LEFT OUTER JOIN [Landing].[dbo].[Prop_Addresses] PA ON AUP.Acc_Unit = PA.Prop_Ref
            INNER JOIN [Landing].[dbo].[Admin_Allocations] AA ON AUP.SCH_Code = AA.SCH_Code
            LEFT OUTER JOIN [Landing].[dbo].[Admin_Allocations_ALA] AAA ON AUP.SCH_Code = AAA.SCH_Code
            LEFT JOIN ReportVoidEvents VOID
            ON P.Prop_Ref = VOID.Prop_Ref
        WHERE RPTC.TIN_MAIN_TENANT_IND = 'Y'
           AND T.TEN_SRCE_Desc IN (
                'HOMES DIRECT'
                ,'New Property Handover'
                ,'Nomination'
                ,'Referral'
                ,'Choice Based Letting'
                ,'Midland Heart Homes' 
                )
           AND AEM.HTL_Code = 'HTLCASOPSRET'
         --  AND T.TCY_ACT_START_DATE BETWEEN @StartOfLastMonth AND @EndOfLastMonth
         AND T.TCY_ACT_START_DATE BETWEEN @StartDate AND @EndDate
           AND AP.Account_Type_Desc = 'RENT ACCOUNT'
        OPTION (RECOMPILE);
        SELECT DISTINCT SourceAccountRef AS Account_Ref
        INTO #Scope FROM #ReportRows WHERE SourceAccountRef IS NOT NULL;
        CREATE UNIQUE CLUSTERED INDEX IX_Scope ON #Scope (Account_Ref);

        IF @RunMode = 'REPORT'
        BEGIN
            ;WITH AccountGross AS (
                SELECT T.Account_Ref, SUM(T.Gross_Rent) AS Gross_Rent
                FROM [Landing].[dbo].[Transactions_Recent_Account_Detail] T
                INNER JOIN #Scope S ON T.Account_Ref = S.Account_Ref
                GROUP BY T.Account_Ref
            )
            SELECT
                R.[TenancyRef],
                R.[EMBusinessSubAreaDesc],
                R.[EMSubDesc],
                R.[TenancyCreatedBy],
                R.[TenancyStartDate],
                R.[TenancySourceDesc],
                R.[PropertyTypeDesc],
                R.[BedsDescShort],
                R.[LocalAuthorityDesc],
                R.[ALAPatchDesc],
                R.[StartOfLastMonth],
                R.[VoidReasonCode],
                R.[VoidReasonDesc],
                R.[EndOfLastMonth],
                R.[ALPatchDesc],
                R.[TenancyCreatedDate],
                R.[EMBusinessAreaDesc],
                R.[PersonRef],
                R.[IRPatchDesc],
                R.[TenureDesc],
                R.[TotalRentCharge],
                R.[PropertyRef],
                R.[TotalServiceCharge],
                R.[TotalServiceChargeWklyEqv],
                R.[TotalRentChargeWklyEqv],
                R.[TotalOtherCharge],
                R.[TotalOtherChargeWklyEqv],
                R.[TenancyTypeCode],
                SUM(G.Gross_Rent) AS GrossRent,
                R.[RPContractorCode],
                R.[RPContractorDesc],
                R.[TenancyTypeDescription],
                R.[BasicRent],
                R.[FairRent],
                R.[RegRent],
                R.[NewRegRent],
                R.[Nroshtr],
                R.[Reletrent],
                R.[PreviousTenancyRefNo],
                R.[PreviousVoidStartDate],
                R.[EMTeamLeaderDesc],
                R.[EMTeamLeaderCode],
                R.[DaysTurnaround],
                R.[VoidInstanceRef],
                R.[KeysReceivedKeyrEventDate],
                R.[KeysToLettingsTeamKeylEventDate],
                R.[VoidOccupancyStartDate],
                R.[VoidOccupancyEndDate],
                R.[DaysReadyToLet]
            FROM #ReportRows AS R
            LEFT JOIN AccountGross AS G ON R.SourceAccountRef = G.Account_Ref
            GROUP BY
                R.[TenancyRef],
                R.[EMBusinessSubAreaDesc],
                R.[EMSubDesc],
                R.[TenancyCreatedBy],
                R.[TenancyStartDate],
                R.[TenancySourceDesc],
                R.[PropertyTypeDesc],
                R.[BedsDescShort],
                R.[LocalAuthorityDesc],
                R.[ALAPatchDesc],
                R.[StartOfLastMonth],
                R.[VoidReasonCode],
                R.[VoidReasonDesc],
                R.[EndOfLastMonth],
                R.[ALPatchDesc],
                R.[TenancyCreatedDate],
                R.[EMBusinessAreaDesc],
                R.[PersonRef],
                R.[IRPatchDesc],
                R.[TenureDesc],
                R.[TotalRentCharge],
                R.[PropertyRef],
                R.[TotalServiceCharge],
                R.[TotalServiceChargeWklyEqv],
                R.[TotalRentChargeWklyEqv],
                R.[TotalOtherCharge],
                R.[TotalOtherChargeWklyEqv],
                R.[TenancyTypeCode],
                R.[RPContractorCode],
                R.[RPContractorDesc],
                R.[TenancyTypeDescription],
                R.[BasicRent],
                R.[FairRent],
                R.[RegRent],
                R.[NewRegRent],
                R.[Nroshtr],
                R.[Reletrent],
                R.[PreviousTenancyRefNo],
                R.[PreviousVoidStartDate],
                R.[EMTeamLeaderDesc],
                R.[EMTeamLeaderCode],
                R.[DaysTurnaround],
                R.[VoidInstanceRef],
                R.[KeysReceivedKeyrEventDate],
                R.[KeysToLettingsTeamKeylEventDate],
                R.[VoidOccupancyStartDate],
                R.[VoidOccupancyEndDate],
                R.[DaysReadyToLet];
            RETURN;
        END;

        /* Current year and scoped accounts. Retain all duplicate staging account rows. */
        SET @Stage = N'01 Current year and account scope';
        DECLARE @CurrentYear int;
        IF (SELECT COUNT_BIG(*) FROM [Landing].[dbo].[Time_Fin_Calendar] WHERE Latest_Week='Y') <> 1
            THROW 51005, 'Current year calendar must return exactly one row.', 1;
        SELECT @CurrentYear = [Year] FROM [Landing].[dbo].[Time_Fin_Calendar] WHERE Latest_Week='Y';
        IF @CurrentYear IS NULL THROW 51005, 'Current year cannot be NULL.', 1;

        SELECT A.Account_Ref, A.RAC_ACCNO, A.REN_Code, A.Sys_PRO_REFNO,
               A.Account_End_Date
        INTO #ScopeAccounts
        FROM [Landing].[dbo].[Accounts] A
        WHERE EXISTS (SELECT 1 FROM #Scope S WHERE S.Account_Ref=A.Account_Ref);
        CREATE INDEX IX_ScopeAccounts_RAC ON #ScopeAccounts(RAC_ACCNO);
        CREATE INDEX IX_ScopeAccounts_Ref ON #ScopeAccounts(Account_Ref);
        CREATE INDEX IX_ScopeAccounts_Property ON #ScopeAccounts(Sys_PRO_REFNO);

        -- The original UNION with the pre-2003 static table cannot contribute
        -- to current-year activity (which is restricted to Year >= 2007).
        -- DISTINCT preserves the original UNION's duplicate-removal semantics.
        SELECT DISTINCT [Year], [Week], Weekly_Start_Date, Weekly_End_Date,
               Monthly_Start_Date, Monthly_End_Date, YearWeek
        INTO #CurrentCalendar
        FROM [Landing].[dbo].[Time_Fin_Calendar] WHERE [Year]=@CurrentYear AND [Year]>=2007;

        SELECT APE_AYE_YEAR, APE_PERIOD_NO, APE_AYE_AUN_CODE, APE_START_DATE, APE_END_DATE
        INTO #AdminPeriods
        FROM [Landing].[dbo].[ADMIN_PERIODS] WHERE APE_ADMIN_PERIOD_TYPE='BAL';
        CREATE INDEX IX_AdminPeriods ON #AdminPeriods(APE_AYE_YEAR, APE_PERIOD_NO, APE_AYE_AUN_CODE);

        -- Inter3: only the XML key columns are needed. No unique index:
        -- a non-void and a void row can share an account/week.
        -- Derive the account key's character collation from Landing.Accounts,
        -- while retaining the varchar(25) / decimal XML key data types.
        SELECT TOP (0) CAST(A.Account_Ref AS varchar(25)) AS Account_Ref,
               CAST(NULL AS decimal(4,0)) AS [Year],
               CAST(NULL AS decimal(2,0)) AS [Week]
        INTO #ActivityWeeks
        FROM #ScopeAccounts A;

        /* Non-void account/week eligibility: keep the original nonzero HAVING.
           Debit element breakdown is a left join to a grouped unique key and
           cannot alter these account/week rows. Reporting dates retain all
           rows sharing a candidate TRA_REFNO, even if not unique globally. */
        SET @Stage = N'02 Non-void account/week eligibility';
        SELECT DISTINCT T.TRA_REFNO
        INTO #TransactionRefs
        FROM [Landing].[dbo].[TRANSACTIONS] T
        WHERE EXISTS (SELECT 1 FROM #ScopeAccounts A WHERE A.RAC_ACCNO=T.TRA_RAC_ACCNO)
          AND T.TRA_REFNO IS NOT NULL;
        CREATE UNIQUE CLUSTERED INDEX IX_TransactionRefs ON #TransactionRefs(TRA_REFNO);

        ;WITH ReportingDate1 AS (
            SELECT T.TRA_REFNO, MAX(ISNULL(Credit.STR_BAL_PERIOD_DATE, Debit.STR_BAL_PERIOD_DATE)) AS Rep_Date
            FROM [Landing].[dbo].[TRANSACTIONS] T
            INNER JOIN #TransactionRefs R ON T.TRA_REFNO=R.TRA_REFNO
            LEFT JOIN [Landing].[dbo].[SUMMARY_TRANSACTIONS] Credit ON T.TRA_STR_REFNO=Credit.STR_REFNO
            LEFT JOIN (
                SELECT D.DDE_TRA_REFNO, S.STR_BAL_PERIOD_DATE
                FROM [Landing].[dbo].[DEBIT_DETAILS] D
                INNER JOIN [Landing].[dbo].[SUMMARY_TRANSACTIONS] S ON D.DDE_STR_REFNO=S.STR_REFNO
            ) Debit ON T.TRA_REFNO=Debit.DDE_TRA_REFNO
            WHERE (T.TRA_DATE >= '20130331' OR T.TRA_EFFECTIVE_DATE >= '20130331')
              AND (Debit.STR_BAL_PERIOD_DATE IS NOT NULL OR Credit.STR_BAL_PERIOD_DATE IS NOT NULL)
            GROUP BY T.TRA_REFNO
        ), ReportingDate2 AS (
            SELECT T.TRA_REFNO, DATEADD(day,DATEDIFF(day,0,
                CASE WHEN T.TRA_DATE<'20070401' AND T.TRA_EFFECTIVE_DATE<'20070401'
                     THEN T.TRA_DATE ELSE ISNULL(D.Rep_Date,T.TRA_DATE) END),0) AS Rep_Date
            FROM [Landing].[dbo].[TRANSACTIONS] T
            INNER JOIN #TransactionRefs R ON T.TRA_REFNO=R.TRA_REFNO
            LEFT JOIN ReportingDate1 D ON T.TRA_REFNO=D.TRA_REFNO
        ), NonVoid AS (
            SELECT A.Account_Ref, C.[Year], C.[Week],
                CASE WHEN Lookup1.Transaction_Group = 'Debit' OR
                                              (T.TRA_TRT_CODE = 'ADJ' AND T.TRA_TRS_CODE <> 'WOFF') THEN isnull(T.TRA_DR, 0) - isnull(T.TRA_CR, 0) ELSE 0 END AS Debit, 
                                              CASE WHEN Lookup1.Transaction_Group = 'Received' THEN ISNULL(T.TRA_CR, 0) - ISNULL(T.TRA_DR, 0) ELSE 0 END AS Received, 
                                              CASE WHEN T.TRA_TRT_CODE = 'ADJ' AND T.TRA_TRS_CODE = 'WOFF' THEN ISNULL(T.TRA_CR, 0) - ISNULL(T.TRA_DR, 0) 
                                              ELSE 0 END AS Write_Off, CASE WHEN Lookup1.Transaction_Group = 'Received' AND 
                                              D.Rep_Date > A.Account_End_Date THEN ISNULL(T.TRA_CR, 0) - ISNULL(T.TRA_DR, 0) ELSE 0 END AS Rec_Former_Acc, 
                                              CASE WHEN Lookup1.Transaction_Group = 'Received' AND (D.Rep_Date <= A.Account_End_Date OR
                                              A.Account_End_Date IS NULL) THEN ISNULL(T.TRA_CR, 0) - ISNULL(T.TRA_DR, 0) ELSE 0 END AS Rec_Current_Acc, 
                                              CASE WHEN Payment_Type = 'Housing Benefit' THEN ISNULL(T.TRA_CR, 0) - ISNULL(T.TRA_DR, 0) ELSE 0 END AS Rec_HB, 
                                              CASE WHEN Payment_Type = 'Supporting_People' THEN ISNULL(T.TRA_CR, 0) - ISNULL(T.TRA_DR, 0) ELSE 0 END AS Rec_SP, 
                                              CASE WHEN Payment_Type = 'Account_Holder' THEN ISNULL(T.TRA_CR, 0) - ISNULL(T.TRA_DR, 0) ELSE 0 END AS Rec_Acc_Holder, 
                                              CASE WHEN Lookup1.Debit_Std = 'Y' THEN isnull(T.TRA_DR, 0) - isnull(T.TRA_CR, 0) ELSE 0 END AS Debit_Standard, 
                                              CASE WHEN Lookup1.Debit_ADJ = 'Y' OR
                                              (T.TRA_TRT_CODE = 'ADJ' AND T.TRA_TRS_CODE <> 'WOFF') THEN isnull(T.TRA_DR, 0) - isnull(T.TRA_CR, 0) 
                                              ELSE 0 END AS Debit_Adjustment
            FROM [Landing].[dbo].[TRANSACTIONS] T
            INNER JOIN #ScopeAccounts A ON T.TRA_RAC_ACCNO=A.RAC_ACCNO
            INNER JOIN [Landing].[dbo].[Lookup_Trans_Type_Group] Lookup1 ON T.TRA_TRT_CODE=Lookup1.TRT_CODE
            INNER JOIN ReportingDate2 D ON T.TRA_REFNO=D.TRA_REFNO
            INNER JOIN #CurrentCalendar C ON
                (A.REN_Code IN ('REN_DAILY','REN_WEEKLY') AND D.Rep_Date BETWEEN C.Weekly_Start_Date AND C.Weekly_End_Date)
                OR (A.REN_Code IN ('REN_MONTHLY','RENQUARTER0A','RENQUARTER0B') AND D.Rep_Date BETWEEN C.Monthly_Start_Date AND C.Monthly_End_Date)
            WHERE T.TRA_RAC_ACCNO NOT IN ('0','1') AND C.[Year]>=2007
        )
        INSERT INTO #ActivityWeeks (Account_Ref,[Year],[Week])
        SELECT Account_Ref,[Year],[Week]
        FROM NonVoid GROUP BY Account_Ref,[Year],[Week]
        HAVING SUM(Debit)<>0 OR SUM(Received)<>0 OR SUM(Write_Off)<>0
            OR SUM(Rec_Former_Acc)<>0 OR SUM(Rec_Current_Acc)<>0 OR SUM(Rec_HB)<>0
            OR SUM(Rec_SP)<>0 OR SUM(Rec_Acc_Holder)<>0
            OR SUM(Debit_Standard)<>0 OR SUM(Debit_Adjustment)<>0;

        /* Void account matching: restrict source transactions to properties of
           report accounts, but keep ALL void account candidates on those properties.
           Unknown account fallback must consider every property. */
        SET @Stage = N'03 Void account/week eligibility';
        SELECT V.VTR_REFNO, V.VTR_PRO_REFNO, V.VTR_EFFECTIVE_DATE
        INTO #VoidTransactions
        FROM [Landing].[dbo].[VOID_TRANSACTIONS] V
        WHERE V.VTR_VOID_TRANSACTION_DATE >= '20070401'
          AND (EXISTS (SELECT 1 FROM #ScopeAccounts A WHERE A.Sys_PRO_REFNO=V.VTR_PRO_REFNO)
               OR EXISTS (SELECT 1 FROM #Scope S WHERE S.Account_Ref='Void Unknown'));
        CREATE INDEX IX_VoidTransactions ON #VoidTransactions(VTR_PRO_REFNO,VTR_EFFECTIVE_DATE);

        SELECT V.VTR_PRO_REFNO,V.VTR_EFFECTIVE_DATE,C.YearWeek AS Start_YearWeek
        INTO #VoidDates
        FROM #VoidTransactions V CROSS JOIN [Landing].[dbo].[Time_Fin_Calendar] C
        WHERE V.VTR_EFFECTIVE_DATE BETWEEN C.Weekly_Start_Date AND C.Weekly_End_Date OR C.YearWeek IS NULL
        GROUP BY V.VTR_PRO_REFNO,V.VTR_EFFECTIVE_DATE,C.YearWeek;

        SELECT A.Account_Ref,D.VTR_PRO_REFNO,D.VTR_EFFECTIVE_DATE,A.REN_Code
        INTO #VoidDirectMatches
        FROM #VoidDates D INNER JOIN [Landing].[dbo].[Accounts] A
          ON A.Sys_PRO_REFNO=D.VTR_PRO_REFNO AND A.Account_Start_Date<=D.VTR_EFFECTIVE_DATE
         AND (A.Account_End_Date>=D.VTR_EFFECTIVE_DATE OR A.Account_End_Date IS NULL)
        WHERE A.Account_Type_Code='VOID';
        CREATE INDEX IX_VoidDirectMatches ON #VoidDirectMatches(VTR_PRO_REFNO,VTR_EFFECTIVE_DATE);

        SELECT D.VTR_PRO_REFNO,D.VTR_EFFECTIVE_DATE,D.Start_YearWeek
        INTO #VoidNonMatches FROM #VoidDates D
        WHERE NOT EXISTS (SELECT 1 FROM #VoidDirectMatches M
                         WHERE M.VTR_PRO_REFNO=D.VTR_PRO_REFNO AND M.VTR_EFFECTIVE_DATE=D.VTR_EFFECTIVE_DATE);
        CREATE INDEX IX_VoidNonMatches ON #VoidNonMatches(VTR_PRO_REFNO,VTR_EFFECTIVE_DATE);

        ;WITH Void_Trans_Account_Week_Match_Inter AS (
            SELECT     Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, T1.Account_Ref
            FROM         #VoidNonMatches AS Void_Trans INNER JOIN
                                      (SELECT     [Accounts].Sys_PRO_REFNO, Time_Fin_Calendar.YearWeek AS Start_YearWeek, 
                                                               MAX([Accounts].Account_Ref) AS Account_Ref
                                        FROM          [Landing].[dbo].[Accounts] AS [Accounts] CROSS JOIN
                                                               [Landing].[dbo].[Time_Fin_Calendar] AS Time_Fin_Calendar
                                        WHERE      ([Accounts].REN_Code IN ('REN_WEEKLY', 'REN_DAILY')) AND ([Accounts].Account_Type_Code = 'VOID') AND 
                                                               ([Accounts].Account_Start_Date BETWEEN Time_Fin_Calendar.Weekly_Start_Date AND 
                                                               Time_Fin_Calendar.Weekly_End_Date)
                                        AND EXISTS (SELECT 1 FROM #VoidNonMatches N WHERE N.VTR_PRO_REFNO=[Accounts].Sys_PRO_REFNO)
                                        GROUP BY [Accounts].Sys_PRO_REFNO, Time_Fin_Calendar.YearWeek) AS T1 ON 
                                  Void_Trans.VTR_PRO_REFNO = T1.Sys_PRO_REFNO AND Void_Trans.Start_YearWeek = T1.Start_YearWeek
            GROUP BY Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, T1.Account_Ref
        ),
        Void_Trans_Account_Month_Match_Inter AS (
            SELECT     Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, T1.Account_Ref
            FROM         #VoidNonMatches AS Void_Trans INNER JOIN
                                      (SELECT     Sys_PRO_REFNO, YEAR(Account_Start_Date) * 100 + MONTH(Account_Start_Date) AS Start_YearMonth, MAX(Account_Ref) 
                                                               AS Account_Ref
                                        FROM          [Landing].[dbo].[Accounts] AS [Accounts]
                                        WHERE      (REN_Code IN ('REN_MONTHLY', 'RENQUARTER0A', 'RENQUARTER0B')) AND (Account_Type_Code = 'VOID')
                                          AND EXISTS (SELECT 1 FROM #VoidNonMatches N WHERE N.VTR_PRO_REFNO=[Accounts].Sys_PRO_REFNO)
                                        GROUP BY Sys_PRO_REFNO, YEAR(Account_Start_Date) * 100 + MONTH(Account_Start_Date)) AS T1 ON 
                                  Void_Trans.VTR_PRO_REFNO = T1.Sys_PRO_REFNO AND YEAR(Void_Trans.VTR_EFFECTIVE_DATE) 
                                  * 100 + MONTH(Void_Trans.VTR_EFFECTIVE_DATE) = T1.Start_YearMonth
            GROUP BY Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, T1.Account_Ref
        ),
        Void_Trans_Account_Before_Match_Inter AS (
            SELECT     T1.VTR_PRO_REFNO, T1.VTR_EFFECTIVE_DATE, MAX([Accounts].Account_Ref) AS Account_Ref
            FROM         (SELECT     Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, MAX(Acc1.Account_Start_Date) AS Nearest_Last_Date
                                   FROM          #VoidNonMatches AS Void_Trans INNER JOIN
                                                          [Landing].[dbo].[Accounts] AS Acc1 ON Void_Trans.VTR_PRO_REFNO = Acc1.Sys_PRO_REFNO AND 
                                                          Void_Trans.VTR_EFFECTIVE_DATE > Acc1.Account_Start_Date
                                   WHERE      (Acc1.Account_Type_Code = 'Void')
                                   GROUP BY Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE) AS T1 INNER JOIN
                                  [Landing].[dbo].[Accounts] AS [Accounts] ON T1.VTR_PRO_REFNO = [Accounts].Sys_PRO_REFNO AND T1.Nearest_Last_Date = [Accounts].Account_Start_Date
            WHERE     ([Accounts].Account_Type_Code = 'Void')
            GROUP BY T1.VTR_PRO_REFNO, T1.VTR_EFFECTIVE_DATE
        ),
        Void_Trans_Account_After_Match_Inter AS (
            SELECT     T1.VTR_PRO_REFNO, T1.VTR_EFFECTIVE_DATE, MAX([Accounts].Account_Ref) AS Account_Ref
            FROM         (SELECT     Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, MIN(Acc1.Account_Start_Date) AS Nearest_Next_Date
                                   FROM          #VoidNonMatches AS Void_Trans INNER JOIN
                                                          [Landing].[dbo].[Accounts] AS Acc1 ON Void_Trans.VTR_PRO_REFNO = Acc1.Sys_PRO_REFNO AND 
                                                          Void_Trans.VTR_EFFECTIVE_DATE < Acc1.Account_Start_Date
                                   WHERE      (Acc1.Account_Type_Code = 'Void')
                                   GROUP BY Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE) AS T1 INNER JOIN
                                  [Landing].[dbo].[Accounts] AS [Accounts] ON T1.VTR_PRO_REFNO = [Accounts].Sys_PRO_REFNO AND T1.Nearest_Next_Date = [Accounts].Account_Start_Date
            WHERE     ([Accounts].Account_Type_Code = 'Void')
            GROUP BY T1.VTR_PRO_REFNO, T1.VTR_EFFECTIVE_DATE
        ),
        Void_Trans_Account_Near_Match_Inter AS (
            SELECT     Non_Match.VTR_PRO_REFNO, Non_Match.VTR_EFFECTIVE_DATE, Week_Match.Account_Ref AS Week_Acc_Ref, 
                                  Month_Match.Account_Ref AS Month_Acc_Ref, Before_Match.Account_Ref AS Before_Acc_Ref, After_Match.Account_Ref AS After_Acc_Ref, 
                                  ISNULL(Week_Match.Account_Ref, ISNULL(Month_Match.Account_Ref, ISNULL(Before_Match.Account_Ref, ISNULL(After_Match.Account_Ref, 
                                  'Void Unknown')))) AS Account_Ref
            FROM         #VoidNonMatches AS Non_Match LEFT OUTER JOIN
                                  Void_Trans_Account_After_Match_Inter AS After_Match ON Non_Match.VTR_PRO_REFNO = After_Match.VTR_PRO_REFNO AND 
                                  Non_Match.VTR_EFFECTIVE_DATE = After_Match.VTR_EFFECTIVE_DATE LEFT OUTER JOIN
                                  Void_Trans_Account_Before_Match_Inter AS Before_Match ON Non_Match.VTR_PRO_REFNO = Before_Match.VTR_PRO_REFNO AND 
                                  Non_Match.VTR_EFFECTIVE_DATE = Before_Match.VTR_EFFECTIVE_DATE LEFT OUTER JOIN
                                  Void_Trans_Account_Month_Match_Inter AS Month_Match ON Non_Match.VTR_PRO_REFNO = Month_Match.VTR_PRO_REFNO AND 
                                  Non_Match.VTR_EFFECTIVE_DATE = Month_Match.VTR_EFFECTIVE_DATE LEFT OUTER JOIN
                                  Void_Trans_Account_Week_Match_Inter AS Week_Match ON Non_Match.VTR_PRO_REFNO = Week_Match.VTR_PRO_REFNO AND 
                                  Non_Match.VTR_EFFECTIVE_DATE = Week_Match.VTR_EFFECTIVE_DATE
        )
        SELECT V.VTR_REFNO,
               ISNULL(D.Account_Ref,ISNULL(N.Account_Ref,'Void Unknown')) AS Account_Ref,
               ISNULL(D.REN_Code,ISNULL(A.REN_Code,'REN_WEEKLY')) AS Ren_Code
        INTO #VoidMatches
        FROM [Landing].[dbo].[Accounts] A INNER JOIN Void_Trans_Account_Near_Match_Inter N
             ON A.Account_Ref=N.Account_Ref
        RIGHT JOIN #VoidTransactions V ON N.VTR_PRO_REFNO=V.VTR_PRO_REFNO
             AND N.VTR_EFFECTIVE_DATE=V.VTR_EFFECTIVE_DATE
        LEFT JOIN #VoidDirectMatches D ON V.VTR_PRO_REFNO=D.VTR_PRO_REFNO
             AND V.VTR_EFFECTIVE_DATE=D.VTR_EFFECTIVE_DATE;
        CREATE INDEX IX_VoidMatches ON #VoidMatches(VTR_REFNO);

        -- Summary date is essential for assigning each void to its financial period.
        -- No void amount or ELEMENTS/RENT_ELEMRATES calculations are required.
        ;WITH VoidSummaryDate AS (
            SELECT D.VDE_VTR_REFNO,MAX(DATEADD(day,DATEDIFF(day,0,S.STR_BAL_PERIOD_DATE),0)) AS Summary_Trans_Date
            FROM [Landing].[dbo].[VOID_DEBIT_DETAILS] D
            INNER JOIN [Landing].[dbo].[SUMMARY_TRANSACTIONS] S ON S.STR_REFNO=D.VDE_STR_REFNO
            WHERE S.STR_BAL_PERIOD_DATE > '20070401' AND S.STR_TRT_CODE IN ('VDS','VDA')
              AND EXISTS (SELECT 1 FROM #VoidMatches V WHERE V.VTR_REFNO=D.VDE_VTR_REFNO)
            GROUP BY D.VDE_VTR_REFNO
        )
        INSERT INTO #ActivityWeeks (Account_Ref,[Year],[Week])
        SELECT V.Account_Ref,P.APE_AYE_YEAR,P.APE_PERIOD_NO
        FROM #VoidMatches V INNER JOIN VoidSummaryDate S ON V.VTR_REFNO=S.VDE_VTR_REFNO
        INNER JOIN #AdminPeriods P ON V.Ren_Code=P.APE_AYE_AUN_CODE
        WHERE P.APE_AYE_YEAR=@CurrentYear AND P.APE_AYE_YEAR>=2007
          AND S.Summary_Trans_Date BETWEEN P.APE_START_DATE AND P.APE_END_DATE
          AND EXISTS (SELECT 1 FROM #Scope X WHERE X.Account_Ref=V.Account_Ref)
        GROUP BY V.Account_Ref,P.APE_AYE_YEAR,P.APE_PERIOD_NO;
        CREATE INDEX IX_ActivityWeeks ON #ActivityWeeks(Account_Ref,[Year],[Week]);

        /* YTD existence, last year and notional balance keys.
           No monetary aggregation is required here except the original non-void
           HAVING and the nonzero balance eligibility predicate. Preserve duplicates
           from the actual (two kinds of activity), LYE and notional joins. */
        SET @Stage = N'04 Account/week eligibility';
        ;WITH FirstActivity AS (
            SELECT A.Account_Ref,A.[Year],MIN(A.[Week]) AS FirstWeek
            FROM #ActivityWeeks A
            INNER JOIN [Landing].[dbo].[Time_Fin_Calendar] C ON A.[Year]=C.[Year] AND A.[Week]=C.[Week]
            WHERE C.[Year]>=2007
            GROUP BY A.Account_Ref,A.[Year]
        ), YTDKeys AS (
            SELECT F.Account_Ref,F.[Year],C.[Week]
            FROM FirstActivity F INNER JOIN [Landing].[dbo].[Time_Fin_Calendar] C
              ON F.[Year]=C.[Year] AND F.FirstWeek<=C.[Week]
            WHERE C.YTD_Inc='Y'
            GROUP BY F.Account_Ref,F.[Year],C.[Week]
        ), LYEKeys AS (
            SELECT CAST(B.ABA_RAC_ACCNO AS varchar(25)) AS Account_Ref,C.[Year],C.[Week]
            FROM [Landing].[dbo].[ACCOUNT_BALANCES] B
            INNER JOIN [Landing].[dbo].[Time_Fin_Calendar] Y ON Y.Year_Last_Week='Y'
             AND B.ABA_DATE BETWEEN Y.Weekly_Start_Date AND Y.Weekly_End_Date
            INNER JOIN [Landing].[dbo].[Time_Fin_Calendar] C ON Y.[Year]+1=C.[Year]
            WHERE B.ABA_BALANCE<>0 AND C.YTD_Inc='Y' AND C.[Year]=@CurrentYear AND C.[Year]>=2007
              AND EXISTS (SELECT 1 FROM #Scope S WHERE S.Account_Ref=CAST(B.ABA_RAC_ACCNO AS varchar(25)))
        ), ActivityYTD AS (
            SELECT Y.Account_Ref,Y.[Year],Y.[Week]
            FROM YTDKeys Y LEFT JOIN #ActivityWeeks A ON A.Account_Ref=Y.Account_Ref AND A.[Year]=Y.[Year] AND A.[Week]=Y.[Week]
        ), Inter4Keys AS (
            SELECT ISNULL(Y.Account_Ref,L.Account_Ref) AS Account_Ref,
                   ISNULL(Y.[Year],L.[Year]) AS [Year],ISNULL(Y.[Week],L.[Week]) AS [Week]
            FROM ActivityYTD Y FULL OUTER JOIN LYEKeys L ON Y.Account_Ref=L.Account_Ref AND Y.[Year]=L.[Year] AND Y.[Week]=L.[Week]
        ), RecentBalanceAccounts AS (
            SELECT B.ABA_RAC_ACCNO FROM [Landing].[dbo].[ACCOUNT_BALANCES] B
            WHERE B.ABA_DATE>'20130331' AND B.ABA_NOTIONAL_BALANCE<>0
              AND EXISTS (SELECT 1 FROM #ScopeAccounts A WHERE A.RAC_ACCNO=B.ABA_RAC_ACCNO)
            GROUP BY B.ABA_RAC_ACCNO
        ), NotionalKeys AS (
            SELECT A.Account_Ref,P.APE_AYE_YEAR AS [Year],P.APE_PERIOD_NO AS [Week],
                   CASE WHEN R.ABA_RAC_ACCNO IS NULL THEN 'N' ELSE 'Y' END AS Acc_Bal_Recent
            FROM [Landing].[dbo].[ACCOUNT_BALANCES] B INNER JOIN #ScopeAccounts A ON B.ABA_RAC_ACCNO=A.RAC_ACCNO
            INNER JOIN #AdminPeriods P ON A.REN_Code=P.APE_AYE_AUN_CODE
            LEFT JOIN RecentBalanceAccounts R ON A.RAC_ACCNO=R.ABA_RAC_ACCNO
            WHERE A.Account_Ref NOT IN ('0','1') AND B.ABA_DATE>'20130331'
              AND B.ABA_DATE BETWEEN P.APE_START_DATE AND P.APE_END_DATE
              AND P.APE_AYE_YEAR>=2013 AND P.APE_AYE_YEAR=@CurrentYear
            GROUP BY A.Account_Ref,P.APE_AYE_YEAR,P.APE_PERIOD_NO,
                     CASE WHEN R.ABA_RAC_ACCNO IS NULL THEN 'N' ELSE 'Y' END
        )
        SELECT ISNULL(N.Account_Ref,I.Account_Ref) AS Account_Ref,
               ISNULL(N.[Year],I.[Year]) AS [Year],ISNULL(N.[Week],I.[Week]) AS [Week]
        INTO #EligibleWeeks
        FROM Inter4Keys I FULL OUTER JOIN NotionalKeys N ON I.Account_Ref=N.Account_Ref AND I.[Year]=N.[Year] AND I.[Week]=N.[Week]
        WHERE ISNULL(N.[Year],I.[Year])=@CurrentYear AND (N.Acc_Bal_Recent='Y' OR I.Account_Ref IS NOT NULL);
        CREATE INDEX IX_EligibleWeeks ON #EligibleWeeks(Account_Ref,[Year],[Week]);

        /* Gross rent: same supplied 2012 view, restricted to report accounts
           and current year. Keep grouping by RAC_ACCNO and REN_Code because
           these can cause more than one gross record per Account_Ref/week. */
        SET @Stage = N'05 Gross rent and historical rows';
        SELECT A.Account_Ref,A.RAC_ACCNO,A.REN_Code,C.[Year],C.[Week],SUM(R.SRE_GROSS_RENT) AS Gross_Rent
        INTO #Gross
        FROM [Landing].[dbo].[SUMMARY_RENTS] R INNER JOIN #ScopeAccounts A ON R.SRE_RAC_ACCNO=A.RAC_ACCNO
        INNER JOIN [Landing].[dbo].[Time_Fin_Calendar] C ON R.SRE_START_DATE<=C.Weekly_End_Date
        WHERE C.[Year]=@CurrentYear AND C.[Year]>=2013 AND C.YTD_Inc='y'
          AND (R.SRE_END_DATE IS NULL OR R.SRE_END_DATE>=C.Weekly_End_Date)
        GROUP BY A.Account_Ref,A.RAC_ACCNO,A.REN_Code,C.[Year],C.[Week];
        CREATE INDEX IX_Gross ON #Gross(Account_Ref,[Year],[Week]);

        -- HB was only used for amounts not reported here. On a single-RAC account
        -- its grouped LEFT JOIN is guaranteed to have at most one match. For
        -- multi-RAC accounts retain the original HB membership/duplicate behavior.
        SELECT A.Account_Ref
        INTO #MultiRac
        FROM #ScopeAccounts A
        GROUP BY A.Account_Ref HAVING COUNT(DISTINCT A.RAC_ACCNO)>1;
        CREATE UNIQUE CLUSTERED INDEX IX_MultiRac ON #MultiRac(Account_Ref);

        SELECT TOP (0) A.Account_Ref,A.RAC_ACCNO,C.[Year],C.[Week]
        INTO #HBKeys FROM #ScopeAccounts A CROSS JOIN [Landing].[dbo].[Time_Fin_Calendar] C;
        IF EXISTS (SELECT 1 FROM #MultiRac M INNER JOIN #Gross G ON M.Account_Ref=G.Account_Ref)
        BEGIN
            IF OBJECT_ID(N'[Landing].[dbo].[HB_HISTORY]',N'U') IS NULL
                THROW 51106, 'Multi-RAC report accounts require physical HB_HISTORY to preserve original gross row multiplicity.', 1;
            -- Find award end dates only for RACs that may multiply Gross_Rent.
            EXEC sys.sp_executesql N'
;WITH AwardPeriods AS (
                SELECT H.HHI_RAC_ACCNO,H.HHI_AWARD_FROM_DATE,
                       CASE WHEN DATEADD(day,-1,N.Award_Next_Date)<H.HHI_AWARD_TO_DATE THEN DATEADD(day,-1,N.Award_Next_Date)
                            WHEN N.Award_Next_Date IS NOT NULL AND H.HHI_AWARD_TO_DATE IS NULL THEN DATEADD(day,-1,N.Award_Next_Date)
                            ELSE H.HHI_AWARD_TO_DATE END AS Award_End_Date
                FROM [Landing].[dbo].[HB_HISTORY] H
                OUTER APPLY (SELECT MIN(H2.HHI_AWARD_FROM_DATE) AS Award_Next_Date
                             FROM [Landing].[dbo].[HB_HISTORY] H2
                             WHERE H2.HHI_RAC_ACCNO=H.HHI_RAC_ACCNO AND H2.HHI_CLAIM_NO=H.HHI_CLAIM_NO
                               AND H2.HHI_AWARD_FROM_DATE>H.HHI_AWARD_FROM_DATE AND H2.HHI_SOURCE IN (''P'',''S'')) N
                WHERE H.HHI_SOURCE IN (''P'',''S'')
                  AND EXISTS (SELECT 1 FROM #ScopeAccounts A INNER JOIN #MultiRac M ON A.Account_Ref=M.Account_Ref
                              WHERE A.RAC_ACCNO=H.HHI_RAC_ACCNO)
                  AND EXISTS (SELECT 1 FROM [Landing].[dbo].[Accounts] A WHERE A.RAC_ACCNO=H.HHI_RAC_ACCNO
                              AND (A.Account_End_Date IS NULL OR A.Account_End_Date>=''20070401''))
            )
            INSERT INTO #HBKeys(Account_Ref,RAC_ACCNO,[Year],[Week])
            SELECT DISTINCT A.Account_Ref,A.RAC_ACCNO,C.[Year],C.[Week]
            FROM AwardPeriods H INNER JOIN #ScopeAccounts A ON H.HHI_RAC_ACCNO=A.RAC_ACCNO
            INNER JOIN #MultiRac M ON M.Account_Ref=A.Account_Ref
            INNER JOIN [Landing].[dbo].[Time_Fin_Calendar] C ON H.HHI_AWARD_FROM_DATE<C.Weekly_End_Date
            WHERE C.[Year]=@CurrentYear AND C.[Year]>=2007 AND C.YTD_Inc=''y''
              AND (H.Award_End_Date IS NULL OR (H.Award_End_Date>=''20070401'' AND H.Award_End_Date>=C.Weekly_End_Date));', N'@CurrentYear int', @CurrentYear=@CurrentYear;
        END;
        CREATE INDEX IX_HBKeys ON #HBKeys(Account_Ref,[Year],[Week]);

        -- Use the physical history table's data types for current rows, just as
        -- the full Inter6 INSERT did. Retain all historical records, no sums yet.
        SELECT H.Account_Ref,H.[Year],H.[Week],H.Gross_Rent
        INTO #RentDetail
        FROM [Landing].[dbo].[Transactions_Recent_Inter6_New] H
        WHERE H.[Year]>=2012 AND H.[Year]<>@CurrentYear
          AND EXISTS (SELECT 1 FROM #Scope S WHERE S.Account_Ref=H.Account_Ref);

        -- Monthly/quarterly debit left joins were each unique on their join
        -- keys; their unused values can be discarded without multiplying rent.
        ;WITH GrossRows AS (
            SELECT A.Account_Ref,G.[Year],G.[Week],G.Gross_Rent
            FROM #ScopeAccounts A INNER JOIN #Gross G ON A.Account_Ref=G.Account_Ref
            LEFT JOIN #HBKeys H ON A.Account_Ref=H.Account_Ref AND G.[Year]=H.[Year] AND G.[Week]=H.[Week]
        )
        INSERT INTO #RentDetail (Account_Ref,[Year],[Week],Gross_Rent)
        SELECT E.Account_Ref,E.[Year],E.[Week],ISNULL(G.Gross_Rent,0)
        FROM #EligibleWeeks E INNER JOIN #ScopeAccounts A ON E.Account_Ref=A.Account_Ref
        INNER JOIN #AdminPeriods P ON A.REN_Code=P.APE_AYE_AUN_CODE AND E.[Year]=P.APE_AYE_YEAR AND E.[Week]=P.APE_PERIOD_NO
        INNER JOIN [Landing].[dbo].[Time_Fin_Calendar] C ON E.[Year]=C.[Year] AND E.[Week]=C.[Week]
        LEFT JOIN GrossRows G ON E.Account_Ref=G.Account_Ref AND E.[Year]=G.[Year] AND E.[Week]=G.[Week]
        WHERE E.[Year]=@CurrentYear AND E.[Year]>=2012;
        CREATE INDEX IX_RentDetail ON #RentDetail(Account_Ref,[Year],[Week]) INCLUDE (Gross_Rent);

        -- Retain Inter7 account/admin joins exactly (they may multiply rows).
        -- Reduce to one total per account before the report's descriptor joins.
        SELECT T.Account_Ref,SUM(T.Gross_Rent) AS Gross_Rent
        INTO #RentTotals
        FROM #RentDetail T INNER JOIN #AdminPeriods P ON T.[Year]=P.APE_AYE_YEAR AND T.[Week]=P.APE_PERIOD_NO
        INNER JOIN #ScopeAccounts A ON T.Account_Ref=A.Account_Ref AND P.APE_AYE_AUN_CODE=A.REN_Code
        WHERE T.[Year]>=2012 GROUP BY T.Account_Ref;
        CREATE UNIQUE CLUSTERED INDEX IX_RentTotals ON #RentTotals(Account_Ref);
        SET @Stage = N'06 Final report';
        SELECT
            R.[TenancyRef],
            R.[EMBusinessSubAreaDesc],
            R.[EMSubDesc],
            R.[TenancyCreatedBy],
            R.[TenancyStartDate],
            R.[TenancySourceDesc],
            R.[PropertyTypeDesc],
            R.[BedsDescShort],
            R.[LocalAuthorityDesc],
            R.[ALAPatchDesc],
            R.[StartOfLastMonth],
            R.[VoidReasonCode],
            R.[VoidReasonDesc],
            R.[EndOfLastMonth],
            R.[ALPatchDesc],
            R.[TenancyCreatedDate],
            R.[EMBusinessAreaDesc],
            R.[PersonRef],
            R.[IRPatchDesc],
            R.[TenureDesc],
            R.[TotalRentCharge],
            R.[PropertyRef],
            R.[TotalServiceCharge],
            R.[TotalServiceChargeWklyEqv],
            R.[TotalRentChargeWklyEqv],
            R.[TotalOtherCharge],
            R.[TotalOtherChargeWklyEqv],
            R.[TenancyTypeCode],
            SUM(G.Gross_Rent) AS GrossRent,
            R.[RPContractorCode],
            R.[RPContractorDesc],
            R.[TenancyTypeDescription],
            R.[BasicRent],
            R.[FairRent],
            R.[RegRent],
            R.[NewRegRent],
            R.[Nroshtr],
            R.[Reletrent],
            R.[PreviousTenancyRefNo],
            R.[PreviousVoidStartDate],
            R.[EMTeamLeaderDesc],
            R.[EMTeamLeaderCode],
            R.[DaysTurnaround],
            R.[VoidInstanceRef],
            R.[KeysReceivedKeyrEventDate],
            R.[KeysToLettingsTeamKeylEventDate],
            R.[VoidOccupancyStartDate],
            R.[VoidOccupancyEndDate],
            R.[DaysReadyToLet]
        FROM #ReportRows AS R
        LEFT JOIN #RentTotals AS G ON R.SourceAccountRef = G.Account_Ref
        GROUP BY
            R.[TenancyRef],
            R.[EMBusinessSubAreaDesc],
            R.[EMSubDesc],
            R.[TenancyCreatedBy],
            R.[TenancyStartDate],
            R.[TenancySourceDesc],
            R.[PropertyTypeDesc],
            R.[BedsDescShort],
            R.[LocalAuthorityDesc],
            R.[ALAPatchDesc],
            R.[StartOfLastMonth],
            R.[VoidReasonCode],
            R.[VoidReasonDesc],
            R.[EndOfLastMonth],
            R.[ALPatchDesc],
            R.[TenancyCreatedDate],
            R.[EMBusinessAreaDesc],
            R.[PersonRef],
            R.[IRPatchDesc],
            R.[TenureDesc],
            R.[TotalRentCharge],
            R.[PropertyRef],
            R.[TotalServiceCharge],
            R.[TotalServiceChargeWklyEqv],
            R.[TotalRentChargeWklyEqv],
            R.[TotalOtherCharge],
            R.[TotalOtherChargeWklyEqv],
            R.[TenancyTypeCode],
            R.[RPContractorCode],
            R.[RPContractorDesc],
            R.[TenancyTypeDescription],
            R.[BasicRent],
            R.[FairRent],
            R.[RegRent],
            R.[NewRegRent],
            R.[Nroshtr],
            R.[Reletrent],
            R.[PreviousTenancyRefNo],
            R.[PreviousVoidStartDate],
            R.[EMTeamLeaderDesc],
            R.[EMTeamLeaderCode],
            R.[DaysTurnaround],
            R.[VoidInstanceRef],
            R.[KeysReceivedKeyrEventDate],
            R.[KeysToLettingsTeamKeylEventDate],
            R.[VoidOccupancyStartDate],
            R.[VoidOccupancyEndDate],
            R.[DaysReadyToLet];
    END TRY
    BEGIN CATCH
        SELECT @Stage AS FailedStage,ERROR_NUMBER() AS ErrorNumber,
               ERROR_LINE() AS ErrorLine,ERROR_MESSAGE() AS ErrorMessage;
        THROW;
    END CATCH;
END;
GO
