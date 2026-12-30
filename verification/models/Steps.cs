// The first actor to acquire the gate runs through publication or removal.
// In the control without the gate, run each delete exactly at its old gap.
public required string Order { get; init; }
private int _next;
private readonly TaskCompletionSource _allowManifestDelete = new(TaskCreationOptions.RunContinuationsAsynchronously);
private bool _removedFile;
public Task Removal { get; private set; } = Task.CompletedTask;

private async Task BeforeAsync(char action, GgufModel model, CancellationToken token)
{
    while (_next < Order.Length && Order[_next] != action)
    {
        switch (Order[_next++])
        {
            case 'X': Removal = RemoveAsync(model, token); break;
            case 'Y':
                _allowManifestDelete.TrySetResult();
                if (_removedFile) { await Removal.ConfigureAwait(false); }
                break;
            default: throw new InvalidOperationException(Order);
        }
    }
    if (action == '!' && _next == Order.Length) { return; }
    if (_next == Order.Length || Order[_next++] != action) { throw new InvalidOperationException(Order); }
}

private Task EnterAsync(CancellationToken token)
{
    var gate = Publication.WaitAsync(token);
    // If removal owns the gate, the pending manifest deletion must
    // finish before the import can run any more steps.
    if (!gate.IsCompleted) { _allowManifestDelete.TrySetResult(); }
    return gate;
}
