struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn down(n: u8, d: D) -> i32 {
    let local = D { id: 100 + d.id };
    if n == 0 {
        d.id
    } else {
        down(n - 1, D { id: d.id + 1 })
    }
}

// Each level of a recursion drops its own locals and parameter.
fn main() {
    println!("{}", down(3, D { id: 1 }));
}
