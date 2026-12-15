import SQLKit

/// Adopt only for single, independent statements that do not alter session state.
/// Use a dedicated connection or SQLDatabase.withSession for stateful operations.
public protocol PostgresPipelineExpression: SQLExpression {}

func allowsPostgresPipelining(_ expression: any SQLExpression) -> Bool {
    switch expression {
    case let select as SQLSelect:
        return select.lockingClause == nil && select.tableExpressionGroup == nil
    case let insert as SQLInsert:
        return insert.tableExpressionGroup == nil
    case let update as SQLUpdate:
        return update.tableExpressionGroup == nil
    case let delete as SQLDelete:
        return delete.tableExpressionGroup == nil
    case let list as SQLList:
        // Fluent wraps inserts with an additional RETURNING clause to read the ID.
        guard list.expressions.count == 2, (list.separator as? SQLRaw)?.sql == " ",
            let insert = list.expressions[0] as? SQLInsert, list.expressions[1] is SQLReturning
        else { return false }
        return insert.tableExpressionGroup == nil
    case is any PostgresPipelineExpression:
        return true
    default:
        return false
    }
}
