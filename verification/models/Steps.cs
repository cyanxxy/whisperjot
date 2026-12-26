// Inserted into an isolated copy of ImportedModels. Each hook consumes
// consecutive removal operations before the next import action.
public required string Order { get; init; }
private int _next;

private void Before(char action, GgufModel model)
{
    while (_next < Order.Length && Order[_next] != action)
    {
        switch (Order[_next++])
        {
            case 'X': /* delete bytes */ break;
            case 'Y': /* delete manifest */ break;
            default: throw new InvalidOperationException(Order);
        }
    }
    if (action == '!' && _next == Order.Length) { return; }
    if (_next == Order.Length || Order[_next++] != action) { throw new InvalidOperationException(Order); }
}
